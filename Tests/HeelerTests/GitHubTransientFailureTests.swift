import Foundation
import Testing

@testable import Heeler

/// GitHub answers 502 now and then. The tab keeps the list it has, asks again by itself with a growing wait while it
/// is on screen, says what is happening in plain words, and offers Check Again only for what waiting cannot fix.
@MainActor
struct GitHubTransientFailureTests {
    private static let octo = "octo"

    private static func frames(_ status: Int32, out: String, err: String) -> GitHubCLIOutcome {
        let nonce = "N0NCE"
        func frame(_ name: String, _ content: String = "") -> String { "\n\(nonce) \(name)\n\(content)" }
        let text = frame("osLinux") + frame("route exec") + frame("rc\(status)") + frame("out", out)
            + frame("err", err) + frame("done")
        return GitHubCLIOutcome(stdout: Data(text.utf8), nonce: nonce)!
    }

    static func answer() -> GitHubCLIOutcome {
        let search = #"{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}"#
        let fields = GitHubListRead.defaultSearches.indices.map { #""s\#($0)":\#(search)"# }.joined(separator: ",")
        return frames(0, out: #"{"data":{"viewer":{"login":"\#(octo)"},\#(fields)}}"#, err: "")
    }

    static func failing(_ words: String) -> GitHubCLIOutcome { frames(1, out: "", err: words) }

    @MainActor
    private final class FakeGitHub: GitHubHostAccess {
        var script: [GitHubCLIOutcome]
        var connected = true
        private(set) var runs = 0
        private(set) var forgotten = 0
        private var heldGatedRuns: [CheckedContinuation<Void, Never>] = []
        var holdEveryRun = false
        private var heldRuns: [CheckedContinuation<Void, Never>] = []
        var entered = false
        var gate = false

        init(_ script: [GitHubCLIOutcome]) { self.script = script }

        func setNext(_ outcome: GitHubCLIOutcome) {
            script = [outcome]
        }

        func isConnected(_ recordID: Host.ID) -> Bool { connected }
        func isNativeWindows(_ recordID: Host.ID) -> Bool { false }
        func forgetGitHubRoutes(_ recordIDs: [Host.ID]) { forgotten += 1 }
        func runGitHubSeamScript(_ script: Data, on recordID: Host.ID) async throws -> GitExecResult {
            throw TransportError.hostFeatureUnavailable(feature: "GitHub")
        }

        func runGitHub(_ request: GitHubCLIRequest, on recordID: Host.ID) async throws -> GitHubCLIOutcome {
            runs += 1
            entered = true
            if gate { await withCheckedContinuation { heldGatedRuns.append($0) } }
            if holdEveryRun {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        heldRuns.append(continuation)
                    }
                } onCancel: {
                    Task { @MainActor in
                        let pending = self.heldRuns
                        self.heldRuns = []
                        for c in pending { c.resume() }
                    }
                }
                try Task.checkCancellation()
            }
            return script.count > 1 ? script.removeFirst() : script[0]
        }

        func open() {
            gate = false
            let pending = heldGatedRuns
            heldGatedRuns = []
            for continuation in pending { continuation.resume() }
        }

        func releaseAllHeld() {
            holdEveryRun = false
            let pending = heldRuns
            heldRuns = []
            for continuation in pending { continuation.resume() }
        }
    }

    private actor Sleeper {
        private(set) var delays: [Duration] = []
        private var parked: [CheckedContinuation<Void, Never>] = []

        func sleep(_ delay: Duration) async throws {
            delays.append(delay)
            await withCheckedContinuation { parked.append($0) }
            try Task.checkCancellation()
        }

        func release() {
            let waiting = parked
            parked = []
            for continuation in waiting { continuation.resume() }
        }

        func waitForSleeps(_ count: Int) async {
            for _ in 0..<400 where delays.count < count { try? await Task.sleep(for: .milliseconds(5)) }
        }
    }

    private struct Rig {
        let store: GitHubStore
        let gh: FakeGitHub
        let sleeper: Sleeper
        let host: GitHubHost
        let cache: any GitHubListCache
    }

    private func rig(
        _ script: [GitHubCLIOutcome],
        cache: any GitHubListCache = VolatileGitHubListCache(),
        visible: Bool = true,
        readTimeout: Duration = GitHubStore.defaultReadTimeout,
        timeoutSleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) -> Rig {
        let defaults = UserDefaults(suiteName: "github-transient-\(UUID().uuidString)")!
        let gh = FakeGitHub(script)
        let sleeper = Sleeper()
        let store = GitHubStore(
            settings: GitHubSettings(defaults: defaults), cache: cache, now: { Date(timeIntervalSince1970: 1_000) },
            sleep: { try await sleeper.sleep($0) },
            readTimeout: readTimeout,
            timeoutSleep: timeoutSleep ?? { try await Task.sleep(for: $0) })
        store.access = gh
        let machines = ["MacBook", "Other"].map { Host(id: UUID(), name: $0, address: "\($0).local", username: "u") }
        store.setCatalog(machines, hostsOutOfSight: nil)
        store.tab(isVisible: visible)
        return Rig(store: store, gh: gh, sleeper: sleeper, host: store.hosts[0], cache: cache)
    }

    private func lastGood(readAt: Date = Date(timeIntervalSince1970: 500)) -> GitHubList {
        GitHubList(
            login: Self.octo, pullRequests: GitHubItemList(firstPages: []), issues: GitHubItemList(firstPages: []),
            readAt: readAt)
    }

    @Test func theWaitBetweenAsksGrowsFromOneSecondToACapOfThirty() {
        let seconds = (0..<8).map { GitHubRetry.backoff(attempt: $0) }
        #expect(seconds == [1, 2, 4, 8, 16, 30, 30, 30].map { Duration.seconds($0) })
    }

    @Test func aBadGatewayThenTwoMoreKeepTheListAndAskAgainWithGrowingWaitsUntilItClears() async throws {
        let bad = Self.failing("gh: HTTP 502")
        let rig = rig([Self.answer()])
        await rig.store.appear(showing: .pullRequest)
        let first = try #require(rig.store.state(of: rig.host).list)

        rig.gh.setNext(bad)
        await rig.store.refresh(showing: .pullRequest)
        #expect(rig.store.state(of: rig.host).failure == .serviceTrouble(status: 502))
        #expect(rig.store.state(of: rig.host).list == first)
        #expect(rig.store.retry(showing: .pullRequest, on: rig.host)?.attempt == 1)
        await rig.sleeper.waitForSleeps(1)
        await rig.sleeper.release()
        await rig.sleeper.waitForSleeps(2)
        #expect(rig.store.state(of: rig.host).list == first)
        #expect(rig.store.retry(showing: .pullRequest, on: rig.host)?.attempt == 2)
        rig.gh.setNext(Self.answer())
        await rig.sleeper.release()
        await waitUntil { rig.store.state(of: rig.host).failure == nil }

        #expect(await rig.sleeper.delays == [.seconds(1), .seconds(2)])
        #expect(rig.store.retry(showing: .pullRequest, on: rig.host) == nil)
        #expect(rig.store.state(of: rig.host).list != nil)
    }

    @Test func aColdReadThatFindsABadGatewayRetriesAndLandsItsList() async {
        let rig = rig([Self.failing("gh: HTTP 502")])
        await rig.store.appear(showing: .pullRequest)
        #expect(rig.store.state(of: rig.host).list == nil)
        #expect(rig.store.state(of: rig.host).failure == .serviceTrouble(status: 502))
        await rig.sleeper.waitForSleeps(1)
        rig.gh.setNext(Self.answer())
        await rig.sleeper.release()
        await waitUntil { rig.store.state(of: rig.host).list != nil }
        #expect(rig.store.state(of: rig.host).failure == nil)
    }

    @Test func aPermanentFailureIsNeverAskedAgainByItself() async {
        for words in ["gh: HTTP 404: Not Found (https://api.github.com/graphql)", "gh: HTTP 401: Bad credentials"] {
            let rig = rig([Self.failing(words)])
            await rig.store.appear(showing: .pullRequest)
            #expect(rig.store.state(of: rig.host).failure != nil)
            #expect(rig.store.retry(showing: .pullRequest, on: rig.host) == nil)
            #expect(await rig.sleeper.delays.isEmpty)
            #expect(rig.gh.runs >= 1)
            #expect(rig.gh.runs <= GitHubListRead.defaultSearches.count)
        }
    }

    @Test func leavingTheTabStopsTheAsking() async {
        let rig = rig([Self.failing("gh: HTTP 503")])
        await rig.store.appear(showing: .pullRequest)
        let runsAfterInitialRead = rig.gh.runs
        await rig.sleeper.waitForSleeps(1)
        rig.store.tab(isVisible: false)
        await rig.sleeper.release()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.gh.runs == runsAfterInitialRead)
        #expect(rig.store.retry(showing: .pullRequest, on: rig.host) == nil)
    }

    @Test func anAskDueForAHostThatIsNoLongerShownReadsNothing() async throws {
        let rig = rig([Self.failing("gh: HTTP 502")])
        await rig.store.appear(showing: .pullRequest)
        let runsAfterInitialRead = rig.gh.runs
        await rig.sleeper.waitForSleeps(1)
        let other = try #require(rig.store.hosts.first { $0.id != rig.host.id })
        rig.store.select(other)
        await rig.sleeper.release()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.gh.runs == runsAfterInitialRead)
        #expect(rig.store.retry(showing: .pullRequest, on: rig.host) == nil)
    }

    @Test func aPlainTooManyRequestsWithNoHintIsARateLimitAskedAgainWithBackoff() {
        let search = [GitHubListRead.Search(kind: .pullRequest, query: "is:open")]
        let outcome = Self.frames(1, out: "", err: "gh: HTTP 429")
        guard case .failure(let failure) = GitHubListRead.result(of: outcome, searches: search, at: .now) else {
            Issue.record("a 429 must fail")
            return
        }
        #expect(failure == .rateLimited(retryAt: nil))
        #expect(failure.retryDelay(attempt: 0, now: .now) == .seconds(1))
    }

    @Test func aRetryForAFilterThatChangedOrASegmentThatWentReadsNothing() async throws {
        let rig = rig([Self.failing("gh: HTTP 502")])
        var search = GitHubListFilter()
        search.repository = .owner("octo")
        rig.store.setFilter(search, for: .pullRequest)
        await rig.store.appear(showing: .pullRequest)
        let before = rig.gh.runs
        await rig.sleeper.waitForSleeps(1)
        rig.store.setFilter(GitHubListFilter(), for: .pullRequest)
        await rig.sleeper.release()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.gh.runs == before)
        #expect(rig.store.retry(showing: .pullRequest, on: rig.host) == nil)
    }

    @Test func comingBackToARateLimitThatStillWaitsKeepsWaitingForItsEndWithoutReadingEarly() async {
        let limited = Self.frames(
            1, out: "HTTP/2.0 429 Too Many Requests\nretry-after: 30\n\n{\"message\":\"API rate limit exceeded\"}", err: "")
        let rig = rig([limited])
        await rig.store.appear(showing: .pullRequest)
        await rig.sleeper.waitForSleeps(1)
        #expect(await rig.sleeper.delays == [.seconds(31)])
        rig.store.tab(isVisible: false)
        rig.store.tab(isVisible: true)
        await rig.store.appear(showing: .pullRequest)
        await rig.sleeper.waitForSleeps(2)
        #expect(await rig.sleeper.delays == [.seconds(31), .seconds(31)])
        let runsBeforeRelease = rig.gh.runs
        await rig.sleeper.release()
        await waitUntil { rig.gh.runs > runsBeforeRelease }
        #expect(rig.gh.runs > runsBeforeRelease)
    }

    @Test func comingBackToAFilterWhoseRateLimitWaitsReplacesTheTimerOfAnotherFilter() async {
        let limited = Self.frames(
            1, out: "HTTP/2.0 429 Too Many Requests\nretry-after: 30\n\n{\"message\":\"API rate limit exceeded\"}", err: "")
        let rig = rig([limited])
        var first = GitHubListFilter()
        first.repository = .owner("octo")
        var second = GitHubListFilter()
        second.repository = .owner("other")
        rig.store.setFilter(first, for: .pullRequest)
        await rig.store.appear(showing: .pullRequest)
        rig.store.setFilter(second, for: .pullRequest)
        await rig.store.appear(showing: .pullRequest)
        await rig.sleeper.waitForSleeps(2)
        rig.store.setFilter(first, for: .pullRequest)
        await rig.store.appear(showing: .pullRequest)
        await rig.sleeper.waitForSleeps(3)
        #expect(await rig.sleeper.delays.count == 3)
        let before = rig.gh.runs
        await rig.sleeper.release()
        await waitUntil { rig.gh.runs > before }
        #expect(rig.gh.runs > before)
    }

    @Test func aRateLimitWithNoEndShowsTheTimeTheNextAskIsScheduledFor() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let status = try #require(
            GitHubHostStatus(failure: .rateLimited(retryAt: nil), isConnected: true, retryAt: now.addingTimeInterval(4)))
        #expect(status.subtitle(readAt: nil, now: now) == "Rate limited · Try again in 4s")
        #expect(GitHubReadFailure.rateLimited(retryAt: nil).isOutage)
    }

    @Test func aRateLimitWithAnEndIsAskedAgainOnlyAfterIt() async {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(GitHubReadFailure.rateLimited(retryAt: now.addingTimeInterval(30)).retryDelay(attempt: 4, now: now)
            == .seconds(31))
    }

    @Test func aFailureWhileTheTabIsOutOfSightSchedulesNothingUntilItReturns() async {
        let rig = rig([Self.failing("gh: HTTP 502")], visible: false)
        await rig.store.appear(showing: .pullRequest)
        #expect(await rig.sleeper.delays.isEmpty)
        let runsBeforeReturn = rig.gh.runs
        rig.gh.setNext(Self.answer())
        rig.store.tab(isVisible: true)
        await rig.store.appear(showing: .pullRequest)
        #expect(rig.gh.runs == runsBeforeReturn + GitHubListRead.defaultSearches.count)
        #expect(rig.store.state(of: rig.host).failure == nil)
    }

    @Test func checkAgainStartsTheWaitsOverFromOneSecond() async {
        let bad = Self.failing("gh: HTTP 502")
        let rig = rig([bad])
        await rig.store.appear(showing: .pullRequest)
        await rig.sleeper.waitForSleeps(1)
        await rig.sleeper.release()
        await rig.sleeper.waitForSleeps(2)
        await rig.store.checkAgain(showing: .pullRequest)
        await rig.sleeper.waitForSleeps(3)
        #expect(await rig.sleeper.delays == [.seconds(1), .seconds(2), .seconds(1)])
        #expect(rig.gh.forgotten == 1)
    }

    @Test func aColdLaunchShowsTheSavedListBeforeItsFirstReadReturns() async throws {
        let cache = VolatileGitHubListCache()
        let rig = rig([Self.answer()], cache: cache)
        await cache.save(lastGood(), for: rig.host.id)
        rig.gh.gate = true
        defer { rig.gh.open() }
        let reading = Task { await rig.store.appear(showing: .pullRequest) }
        await waitUntil { rig.gh.entered }
        let shown = try #require(rig.store.shown(.pullRequest, on: rig.host))
        #expect(shown.login == Self.octo)
        #expect(shown.isReading)
        rig.gh.open()
        await reading.value
    }

    @Test func aColdLaunchShowsTheListTheFileCacheKeptBeforeItsFirstReadReturns() async throws {
        let root = URL.temporaryDirectory.appending(path: "github-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_000) }
        let rig = rig([Self.failing("gh: HTTP 502")], cache: FileGitHubListCache(root: root, now: clock))
        await FileGitHubListCache(root: root, now: clock).save(lastGood(), for: rig.host.id)
        rig.gh.gate = true
        defer { rig.gh.open() }
        let reading = Task { await rig.store.appear(showing: .pullRequest) }
        await waitUntil { rig.gh.entered }
        #expect(rig.gh.entered)
        let shown = try #require(rig.store.shown(.pullRequest, on: rig.host))
        #expect(shown.login == Self.octo)
        #expect(shown.isReading)
        rig.gh.open()
        await reading.value
        #expect(rig.store.shown(.pullRequest, on: rig.host)?.login == Self.octo)
        #expect(rig.store.state(of: rig.host).failure == .serviceTrouble(status: 502))
    }

    @Test func gitHubTroubleReadsAsTroubleAndAnythingElseAsItWas() {
        let search = [GitHubListRead.Search(kind: .pullRequest, query: "is:open")]
        func read(_ words: String, status: Int32 = 1) -> GitHubReadFailure? {
            let outcome = Self.frames(status, out: "", err: words)
            if case .failure(let failure) = GitHubListRead.result(of: outcome, searches: search, at: .now) {
                return failure
            }
            return nil
        }
        #expect(read("gh: HTTP 502") == .serviceTrouble(status: 502))
        #expect(read("gh: HTTP 504 (https://api.github.com/graphql)") == .serviceTrouble(status: 504))
        #expect(read("error connecting to api.github.com\ncheck your internet connection") == .serviceTrouble(status: nil))
        for words in ["gh: HTTP 404: Not Found", "gh: HTTP 401: Bad credentials"] {
            if case .failed = read(words) {} else { Issue.record("\(words) is not trouble") }
        }
    }

    @Test func troubleAndTimeoutsRetryAndNoOtherFailureDoesExceptARateLimitWithAnEnd() {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(GitHubReadFailure.serviceTrouble(status: 502).retryDelay(attempt: 0, now: now) == .seconds(1))
        #expect(GitHubReadFailure.timedOut.retryDelay(attempt: 3, now: now) == .seconds(8))
        #expect(GitHubReadFailure.rateLimited(retryAt: now.addingTimeInterval(90)).retryDelay(attempt: 0, now: now)
            == .seconds(91))
        #expect(GitHubReadFailure.rateLimited(retryAt: nil).retryDelay(attempt: 2, now: now) == .seconds(4))
        #expect(GitHubReadFailure.notSignedIn.retryDelay(attempt: 0, now: now) == nil)
        #expect(GitHubReadFailure.failed("gh: HTTP 404").retryDelay(attempt: 0, now: now) == nil)
        #expect(GitHubReadFailure.offline.retryDelay(attempt: 0, now: now) == nil)
    }

    @Test func aBadGatewaySaysSoInPlainWordsAndNeverWearsTheWarningTriangle() throws {
        let trouble = GitHubReadFailure.serviceTrouble(status: 502)
        #expect(GitHubBannerText.message(for: trouble) == "GitHub is having trouble (502). Retrying…")
        #expect(GitHubBannerText.message(for: .serviceTrouble(status: nil)) == "GitHub is having trouble. Retrying…")
        let status = try #require(GitHubHostStatus(failure: trouble, isConnected: true))
        #expect(status.symbol != "exclamationmark.triangle")
        #expect(status.title == "GitHub is having trouble (502)")
        let permanent = try #require(GitHubHostStatus(failure: .failed("gh: HTTP 404"), isConnected: true))
        #expect(permanent.symbol == "exclamationmark.triangle")
    }

    @Test func theLineUnderTheTitleCountsTheRetryOrSaysWhenTheListWasUpdated() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let retrying = try #require(
            GitHubHostStatus(failure: .serviceTrouble(status: 502), isConnected: true, retryAt: now.addingTimeInterval(4)))
        #expect(retrying.subtitle(readAt: now, now: now) == "GitHub is having trouble (502) · Retrying in 4s")
        let idle = try #require(GitHubHostStatus(failure: .serviceTrouble(status: 502), isConnected: true))
        #expect(idle.subtitle(readAt: now, now: now).hasPrefix("GitHub is having trouble (502) · "))
    }

    @Test func emptyCacheTransientFailuresExitReadingIntoRetryableErrorAfterBoundedRetries() async {
        let rig = rig([Self.failing("gh: HTTP 502")])
        await rig.store.appear(showing: .pullRequest)

        // Immediately after first failure, presentation must leave "Reading..." and skeleton placeholders.
        let duringRetry = GitHubListPresentation.resolve(store: rig.store, host: rig.host, kind: .pullRequest)
        #expect(duringRetry.subtitle != .reading)
        #expect(duringRetry.content == .failed(.serviceTrouble(status: 502)))
        #expect(rig.store.retry(showing: .pullRequest, on: rig.host)?.attempt == 1)

        // Drain the bounded auto-retries (attempts 1..maxAutoRetries); after that, retries must stop cleanly.
        for attempt in 1...GitHubStore.maxAutoRetries {
            let runsBefore = rig.gh.runs
            await rig.sleeper.waitForSleeps(attempt)
            await rig.sleeper.release()
            await waitUntil { rig.gh.runs > runsBefore && !rig.store.state(of: rig.host).isReading }
        }

        let runsAfterMax = rig.gh.runs
        #expect(runsAfterMax >= GitHubStore.maxAutoRetries + 1)
        #expect(rig.store.retry(showing: .pullRequest, on: rig.host) == nil)
        let settled = GitHubListPresentation.resolve(store: rig.store, host: rig.host, kind: .pullRequest)
        #expect(settled.screen == .failed)
        #expect(settled.subtitle == nil)
        #expect(!settled.isReading)
    }

    @Test func hungReadHitsBoundedTimeoutAndExitsReadingCleanly() async {
        let rig = rig([Self.answer()], readTimeout: .milliseconds(25))
        rig.gh.holdEveryRun = true
        await rig.store.appear(showing: .pullRequest)

        #expect(!rig.store.state(of: rig.host).isReading)
        #expect(rig.store.state(of: rig.host).failure == .timedOut)
        let presentation = GitHubListPresentation.resolve(store: rig.store, host: rig.host, kind: .pullRequest)
        #expect(presentation.subtitle != .reading)
        #expect(presentation.content == .failed(.timedOut))
        rig.gh.releaseAllHeld()
    }

    @Test func cachedItemsStayVisibleDuringRefreshAndHostDisconnect() async throws {
        let cache = VolatileGitHubListCache()
        let rig = rig([Self.failing("gh: HTTP 502")], cache: cache)
        await cache.save(lastGood(), for: rig.host.id)

        // Hold initial refresh in-flight; cached items remain visible without wiping to skeletons.
        rig.gh.gate = true
        let reading = Task { await rig.store.appear(showing: .pullRequest) }
        await waitUntil { rig.gh.entered }
        let whileReading = GitHubListPresentation.resolve(store: rig.store, host: rig.host, kind: .pullRequest)
        #expect(whileReading.screen == .list)
        guard case .rows(let shownDuringRefresh) = whileReading.content else {
            Issue.record("expected cached rows while refreshing")
            rig.gh.open()
            return
        }
        #expect(shownDuringRefresh.login == Self.octo)
        #expect(whileReading.subtitle == .reading)

        rig.gh.open()
        await reading.value

        // Drop host connection (reconnecting); cached rows must still stay visible under Offline status.
        rig.gh.connected = false
        rig.store.hostConnectionChanged(for: rig.host.records[0], isConnected: false)
        let whileOffline = GitHubListPresentation.resolve(store: rig.store, host: rig.host, kind: .pullRequest)
        #expect(whileOffline.screen == .list)
        guard case .rows = whileOffline.content else {
            Issue.record("expected cached rows to remain visible while offline")
            return
        }
        #expect(whileOffline.status?.kind == .offline)
        #expect(whileOffline.subtitle != .reading)
    }

    @Test func hostReconnectCancelsStaleInFlightReadAndRecoversCleanly() async throws {
        let rig = rig([Self.answer()])
        rig.gh.connected = true
        rig.gh.holdEveryRun = true

        // Start a read that hangs on the pre-reconnect connection.
        let stuckRead = Task { await rig.store.appear(showing: .pullRequest) }
        await waitUntil { rig.gh.entered && rig.store.state(of: rig.host).isReading }

        // Simulate host dropping to reconnecting, then recovering to connected.
        rig.gh.connected = false
        rig.store.hostConnectionChanged(for: rig.host.records[0], isConnected: false)

        rig.gh.releaseAllHeld()
        rig.gh.connected = true
        rig.store.hostConnectionChanged(for: rig.host.records[0], isConnected: true)

        await waitUntil { rig.store.state(of: rig.host).list != nil && !rig.store.state(of: rig.host).isReading }
        await stuckRead.value

        #expect(rig.store.state(of: rig.host).failure == nil)
        #expect(!rig.store.state(of: rig.host).isReading)
        let recovered = GitHubListPresentation.resolve(store: rig.store, host: rig.host, kind: .pullRequest)
        #expect(recovered.screen == .list)
        guard case .rows(let shown) = recovered.content else {
            Issue.record("expected recovered rows after host reconnect")
            return
        }
        #expect(shown.login == Self.octo)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }
}
