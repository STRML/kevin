import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("GitHub list split reads & adaptive 502 fallback")
struct GitHubListReadTests {
    private static let octo = "STRML"

    private static func frames(_ status: Int32, out: String, err: String) -> GitHubCLIOutcome {
        let nonce = "N0NCE"
        func frame(_ name: String, _ content: String = "") -> String { "\n\(nonce) \(name)\n\(content)" }
        let text = frame("osLinux") + frame("route exec") + frame("rc\(status)") + frame("out", out)
            + frame("err", err) + frame("done")
        return GitHubCLIOutcome(stdout: Data(text.utf8), nonce: nonce)!
    }

    private static func itemJSON(number: Int, isPR: Bool = true) -> String {
        let pathKind = isPR ? "pull" : "issues"
        let prefix = isPR ? "PR" : "ISSUE"
        return """
        {"id":"\(prefix)_\(number)","number":\(number),"title":"Item \(number)","url":"https://github.com/\(octo)/repo/\(pathKind)/\(number)","state":"OPEN","updatedAt":"2026-12-03T10:00:00Z","repository":{"nameWithOwner":"\(octo)/repo","owner":{"__typename":"User"}}}
        """
    }

    private static func searchOutcome(
        items: [String] = [],
        totalCount: Int? = nil,
        hasNextPage: Bool = false,
        endCursor: String? = nil
    ) -> GitHubCLIOutcome {
        let cursorJSON = endCursor.map { #""\#($0)""# } ?? "null"
        let count = totalCount ?? items.count
        let nodes = items.joined(separator: ",")
        let search = """
        {"issueCount":\(count),"pageInfo":{"hasNextPage":\(hasNextPage),"endCursor":\(cursorJSON)},"nodes":[\(nodes)]}
        """
        return frames(0, out: #"{"data":{"viewer":{"login":"\#(octo)"},"s0":\#(search)}}"#, err: "")
    }

    private static func queryText(of request: GitHubCLIRequest) -> String {
        request.arguments.first(where: { $0.hasPrefix("query=") }).map { String($0.dropFirst("query=".count)) } ?? ""
    }

    private static func variable(_ name: String, in request: GitHubCLIRequest) -> String? {
        let prefix = "\(name)="
        return request.arguments.first(where: { $0.hasPrefix(prefix) }).map { String($0.dropFirst(prefix.count)) }
    }

    @MainActor
    private final class RecordingGitHubAccess: GitHubHostAccess {
        var recordedRequests: [GitHubCLIRequest] = []
        var handler: @MainActor (GitHubCLIRequest) async throws -> GitHubCLIOutcome
        private(set) var maxInFlightObserved = 0
        private var currentInFlight = 0

        init(handler: @escaping @MainActor (GitHubCLIRequest) async throws -> GitHubCLIOutcome) {
            self.handler = handler
        }

        func isConnected(_ recordID: Host.ID) -> Bool { true }
        func isNativeWindows(_ recordID: Host.ID) -> Bool { false }
        func forgetGitHubRoutes(_ recordIDs: [Host.ID]) {}
        func runGitHubSeamScript(_ script: Data, on recordID: Host.ID) async throws -> GitExecResult {
            throw TransportError.hostFeatureUnavailable(feature: "GitHub")
        }

        func runGitHub(_ request: GitHubCLIRequest, on recordID: Host.ID) async throws -> GitHubCLIOutcome {
            currentInFlight += 1
            maxInFlightObserved = max(maxInFlightObserved, currentInFlight)
            defer { currentInFlight -= 1 }
            recordedRequests.append(request)
            return try await handler(request)
        }
    }

    private func makeStore(access: RecordingGitHubAccess) -> (GitHubStore, GitHubHost) {
        let defaults = UserDefaults(suiteName: "github-split-\(UUID().uuidString)")!
        let store = GitHubStore(
            settings: GitHubSettings(defaults: defaults),
            cache: VolatileGitHubListCache(),
            now: { Date(timeIntervalSince1970: 2_000) }
        )
        store.access = access
        let host = Host(id: UUID(), name: "MacBook", address: "macbook.local", username: "dev")
        store.setCatalog([host], hostsOutOfSight: nil)
        store.tab(isVisible: true)
        return (store, store.hosts[0])
    }

    @Test func defaultPageSizeIsFifteenAndDefaultListSplitsFourSearchesIntoSeparateRequests() async throws {
        #expect(GitHubListRead.pageSize == 15)
        #expect(GitHubListRead.fallbackPageSize == 8)

        let access = RecordingGitHubAccess { _ in
            try? await Task.sleep(for: .milliseconds(5))
            return Self.searchOutcome(items: [Self.itemJSON(number: 1)])
        }
        let (store, host) = makeStore(access: access)

        await store.appear(showing: .pullRequest)

        #expect(store.state(of: host).failure == nil)
        #expect(access.recordedRequests.count == 4)
        #expect(access.maxInFlightObserved <= 2)

        for req in access.recordedRequests {
            let doc = Self.queryText(of: req)
            #expect(doc.contains("s0: search(type: ISSUE, first: 15,"))
            #expect(!doc.contains("s1:"))
            #expect(!doc.contains("s2:"))
            #expect(!doc.contains("s3:"))
        }

        let queries = access.recordedRequests.compactMap { Self.variable("q0", in: $0) }
        #expect(queries.count == 4)
        // Pull Request queries are prioritized first when showing .pullRequest.
        #expect(queries[0].contains("is:pr"))
        #expect(queries[1].contains("is:pr"))
        #expect(queries[2].contains("is:issue"))
        #expect(queries[3].contains("is:issue"))
    }

    @Test func showMorePaginatesUsingEndCursorAtPageSizeFifteen() async throws {
        let firstBatch = (1...15).map { Self.itemJSON(number: $0, isPR: true) }
        let secondBatch = (16...20).map { Self.itemJSON(number: $0, isPR: true) }

        let access = RecordingGitHubAccess { req in
            let q = Self.variable("q0", in: req) ?? ""
            let after = Self.variable("a0", in: req)
            if !q.contains("-author:@me"), q.contains("author:@me"), after == nil {
                return Self.searchOutcome(items: firstBatch, totalCount: 20, hasNextPage: true, endCursor: "CUR_PR_15")
            }
            if !q.contains("-author:@me"), q.contains("author:@me"), after == "CUR_PR_15" {
                return Self.searchOutcome(items: secondBatch, totalCount: 20, hasNextPage: false, endCursor: nil)
            }
            return Self.searchOutcome(items: [], totalCount: 0, hasNextPage: false, endCursor: nil)
        }
        let (store, host) = makeStore(access: access)

        await store.appear(showing: .pullRequest)
        let initial = try #require(store.shown(.pullRequest, on: host))
        #expect(initial.list.items.count == 15)
        #expect(initial.list.hasMore == true)

        access.recordedRequests.removeAll()
        await store.showMore(.pullRequest)

        let paginatedReq = try #require(access.recordedRequests.first)
        #expect(Self.queryText(of: paginatedReq).contains("first: 15"))
        #expect(Self.variable("a0", in: paginatedReq) == "CUR_PR_15")

        let expanded = try #require(store.shown(.pullRequest, on: host))
        #expect(expanded.list.items.count == 20)
        #expect(expanded.list.hasMore == false)
    }

    @Test func http502OnPageSize15AutomaticallyFallsBackToPageSize8AndSucceeds() async throws {
        let fallbackItems = (1...8).map { Self.itemJSON(number: 500 + $0, isPR: true) }
        let access = RecordingGitHubAccess { req in
            let q = Self.variable("q0", in: req) ?? ""
            let doc = Self.queryText(of: req)
            if q.contains("is:pr"), !q.contains("-author:@me"), q.contains("author:@me"), doc.contains("first: 15") {
                return Self.frames(1, out: "", err: "gh: HTTP 502")
            }
            if q.contains("is:pr"), !q.contains("-author:@me"), q.contains("author:@me"), doc.contains("first: 8") {
                return Self.searchOutcome(items: fallbackItems, totalCount: 127, hasNextPage: true, endCursor: "CUR_8")
            }
            return Self.searchOutcome()
        }
        let (store, host) = makeStore(access: access)

        await store.appear(showing: .pullRequest)

        // No 502 error banner or retry should appear because pageSize 8 fallback succeeded.
        #expect(store.state(of: host).failure == nil)
        #expect(store.retry(showing: .pullRequest, on: host) == nil)
        let shown = try #require(store.shown(.pullRequest, on: host))
        #expect(shown.list.items.count == 8)

        let authorRequests = access.recordedRequests.filter {
            let q = Self.variable("q0", in: $0) ?? ""
            return q.contains("is:pr") && !q.contains("-author:@me") && q.contains("author:@me")
        }
        #expect(authorRequests.count == 2)
        #expect(Self.queryText(of: authorRequests[0]).contains("first: 15"))
        #expect(Self.queryText(of: authorRequests[1]).contains("first: 8"))
    }

    @Test func gateway504AndTimeoutAlsoAdaptivelyRetryWithPageSize8() async throws {
        let access = RecordingGitHubAccess { req in
            let q = Self.variable("q0", in: req) ?? ""
            let doc = Self.queryText(of: req)
            if q.contains("is:pr"), q.contains("author:@me"), doc.contains("first: 15") {
                return Self.frames(1, out: "", err: "gh: HTTP 504 (https://api.github.com/graphql)")
            }
            if q.contains("is:issue"), q.contains("assignee:@me"), doc.contains("first: 15") {
                throw TransportError.timedOut
            }
            return Self.searchOutcome(items: [Self.itemJSON(number: 99, isPR: q.contains("is:pr"))])
        }
        let (store, host) = makeStore(access: access)

        await store.appear(showing: .pullRequest)

        #expect(store.state(of: host).failure == nil)
        let prShown = try #require(store.shown(.pullRequest, on: host))
        #expect(!prShown.list.items.isEmpty)
        #expect(access.recordedRequests.contains { Self.queryText(of: $0).contains("first: 8") })
    }

    @Test func deliverGitHubDraftStagesDraftAndRequestsComposerReveal() async throws {
        let suite = "github-send-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let host = Host.fixture(name: "Studio", address: "studio.example")
        let transport = ScriptedTransport(snapshot: .fixture(
            agents: [.fixture(paneID: "p1", status: .idle)],
            workspaces: [.fixture(workspaceID: "w1", label: "Heeler")]))
        let console = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            pins: PinnedAgentsStore(defaults: defaults),
            unread: UnreadAgentsStore(defaults: defaults),
            makeSession: { _, subscriptions in
                EventsSession(
                    subscriptions: subscriptions,
                    connect: { transport },
                    reconnectPolicy: ReconnectPolicy(initialDelay: .milliseconds(10), multiplier: 2, maxDelay: .milliseconds(50)),
                    keepalive: nil)
            })
        defer { console.setHosts([]) }
        console.setHosts([host])
        await console.resume()

        for _ in 0..<100 where console.agents.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let agent = try #require(console.agents.first)

        try await console.deliverGitHubDraft("Review this pull request", to: agent.id)

        #expect(console.composerSession(for: agent).composer.draft == "Review this pull request")
        #expect(console.takeComposerReveal(for: agent.id))
        #expect(!console.takeComposerReveal(for: agent.id))
    }

    @Test func gitHubSendToAgentSwitchesDirectInputToComposerOnAgentDetailOpen() async throws {
        let suite = "github-send-detail-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let host = Host.fixture(name: "Studio", address: "studio.example")
        let transport = ScriptedTransport(snapshot: .fixture(
            agents: [.fixture(paneID: "p1", status: .idle)],
            workspaces: [.fixture(workspaceID: "w1", label: "Heeler")]))
        let hosts = HostStore(volatileHosts: [host])
        let console = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            pins: PinnedAgentsStore(defaults: defaults),
            unread: UnreadAgentsStore(defaults: defaults),
            makeSession: { _, subscriptions in
                EventsSession(
                    subscriptions: subscriptions,
                    connect: { transport },
                    reconnectPolicy: ReconnectPolicy(initialDelay: .milliseconds(10), multiplier: 2, maxDelay: .milliseconds(50)),
                    keepalive: nil)
            })
        defer { console.setHosts([]) }
        console.setHosts([host])
        await console.resume()

        for _ in 0..<100 where console.agents.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let agent = try #require(console.agents.first)

        let inputMode = AgentInputModeSettings(defaults: defaults)
        inputMode.select(.direct)
        #expect(inputMode.isDirect)

        let detailSurface = AgentDetailSurfaceSettings(defaults: defaults)
        detailSurface.select(.terminal)

        try await console.deliverGitHubDraft("Review PR #42", to: agent.id)
        #expect(console.composerSession(for: agent).composer.draft == "Review PR #42")

        let terminal = TerminalSettings(
            themes: TerminalThemeSettings(defaults: defaults),
            zoom: TerminalZoomSettings(defaults: defaults),
            fonts: TerminalFontSettings(defaults: defaults),
            snippets: SnippetStore(defaults: defaults))
        let keyboardHandoff = TerminalKeyboardHandoff(hardwareKeyboard: HardwareKeyboard { false })

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let detail = AgentDetailView(
            agent: agent,
            console: console,
            terminal: terminal,
            inputMode: inputMode,
            detailSurface: detailSurface,
            hosts: hosts.hosts,
            activity: AppActivityCoordinator(),
            keyboardHandoff: keyboardHandoff,
            keyboardInset: TerminalKeyboardInset(),
            stage: .init(isVisible: { true }, terminalAccess: { .holds }),
            onSwitch: { _ in },
            onClosed: {})
            .defaultAppStorage(defaults)
            .transaction { $0.disablesAnimations = true }
        let controller = UIHostingController(rootView: NavigationStack { detail })
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        for _ in 0..<100 where inputMode.isDirect {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(!inputMode.isDirect)
        #expect(inputMode.mode == .composer)
        #expect(!console.takeComposerReveal(for: agent.id))
        #expect(console.composerSession(for: agent).composer.draft == "Review PR #42")
    }
}
