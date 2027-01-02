import Foundation
import HeelerSSH
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// The Swarms tab offered Cards and Board, and the swarm CLI draws both as the same board screen. Cards is the app's
/// own view now: one card for each member with its state, model, task and last post, drawn from the roster the hive
/// reads, while Board stays the CLI's post board.
@MainActor
@Suite("Swarm cards")
struct SwarmCardsTests {
    private func member(
        _ id: String, present: Bool = true, state: String? = nil, doing: String? = nil, role: String? = nil,
        track: String? = nil, model: String? = nil
    ) -> SwarmRoomMember {
        SwarmRoomMember(id: id, present: present, state: state, doing: doing, role: role, track: track, model: model)
    }

    private func post(_ seq: Int, from sender: String, to recipients: String, _ body: String) throws -> SwarmRoomMessage {
        let json: [String: Any] = ["id": "\(seq)-0", "from": sender, "to": recipients, "body": body]
        return try JSONDecoder().decode(SwarmRoomMessage.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func eachShownMemberGetsOneCardWithItsStateTaskModelAndLastPostSentByIt() throws {
        let hive = SwarmHive(members: [
            member("coordinator", state: "working", doing: "Steering build 51", role: "coordinator", model: "opus"),
            member("notify", state: "working", doing: "Real-brain open test", role: "worker", track: "agy", model: "sonnet"),
            member("sol", state: "waiting", role: "verifier"),
            member("gone", present: false, role: "worker"),
        ])
        let posts = [
            try post(1, from: "notify", to: "coordinator", "first"),
            try post(2, from: "coordinator", to: "notify,sol", "assign"),
            try post(3, from: "notify", to: "coordinator", "second"),
        ]

        let cards = SwarmCards(hive: hive, posts: posts)

        #expect(cards.cards.map(\.id) == ["coordinator", "notify", "sol", "gone"])
        let notify = try #require(cards.cards.first { $0.id == "notify" })
        #expect(notify.status == .working)
        #expect(notify.task == "Real-brain open test")
        #expect(notify.member.model == "sonnet")
        #expect(notify.lastPost?.body == "second")
        #expect(cards.cards.first { $0.id == "coordinator" }?.isQueen == true)
        #expect(cards.cards.first { $0.id == "sol" }?.lastPost == nil)
        #expect(cards.cards.first { $0.id == "gone" }?.status == .gone)
    }

    @Test func aMemberWithNoTaskHasNoTaskLine() {
        let cards = SwarmCards(hive: SwarmHive(members: [member("quiet", doing: "")]), posts: [])
        #expect(cards.cards.first?.task == nil)
    }

    private final class Host: @unchecked Sendable {
        let roster: String
        let tail: String
        private let lock = NSLock()
        private(set) var asked: [String] = []

        init(roster: String, tail: String) {
            self.roster = roster
            self.tail = tail
        }

        var client: SwarmRoomsClient {
            SwarmRoomsClient(
                execute: { command, _, _ in
                    let text = self.lock.withLock { () -> String in
                        let key = command.contains("--json roster") ? "roster" : command.contains("--json tail") ? "tail" : "other"
                        self.asked.append(key)
                        return key == "roster" ? self.roster : key == "tail" ? self.tail : "[]"
                    }
                    return SSHExecResult(stdout: Data(text.utf8), stderr: Data(), exitStatus: 0, reachedEOF: true)
                },
                openWatch: { _ in throw SwarmRoomsError.notStarted })
        }
    }

    @Test func theStoreKeepsEachMembersLastPostFromTheRoomsRecentPosts() async {
        let host = Host(
            roster: #"[{"agent":"coordinator","present":true,"state":"working","role":"coordinator"},{"agent":"notify","present":true,"state":"working","role":"worker","doing":"Soak"}]"#,
            tail: [
                #"{"id":"1-0","from":"notify","to":"coordinator","body":"old"}"#,
                #"{"id":"2-0","from":"notify","to":"coordinator","body":"new"}"#,
                #"{"id":"3-0","from":"coordinator","to":"notify","body":"ack"}"#,
            ].joined(separator: "\n") + "\n")
        let store = SwarmHiveStore(room: "alpha", client: { host.client })

        await store.refresh()
        await store.refreshPosts()

        #expect(store.latestPosts["notify"]?.body == "new")
        #expect(store.latestPosts["coordinator"]?.body == "ack")
        #expect(store.hive?.queen?.id == "coordinator")
    }

    @Test func theStoresBoardKeepsEachPostOnceAcrossOverlappingTailReadsAndSurvivesAFailedRead() async {
        let first = Host(
            roster: "[]",
            tail: [#"{"id":"1-0","from":"a","to":"b","body":"one"}"#, #"{"id":"2-0","from":"a","to":"b","body":"two"}"#]
                .joined(separator: "\n") + "\n")
        let second = Host(
            roster: "[]",
            tail: [#"{"id":"2-0","from":"a","to":"b","body":"two"}"#, #"{"id":"3-0","from":"b","to":"a","body":"three"}"#]
                .joined(separator: "\n") + "\n")
        let failing = FailingSwitch()
        let secondRead = FailingSwitch()
        let store = SwarmHiveStore(room: "alpha", client: { failing.failing ? nil : (secondRead.failing ? second.client : first.client) })

        await store.refreshBoard()
        secondRead.failing = true
        await store.refreshBoard()
        failing.failing = true
        await store.refreshBoard()

        #expect(store.board.posts.map(\.id) == [.stream("1-0"), .stream("2-0"), .stream("3-0")])
        #expect(store.board.posts.map(\.text) == ["one", "two", "three"])
    }

    @Test func aTailReadThatFailsSaysWhyUntilOneSucceedsAndAnUnavailableSwarmSaysSo() async {
        let host = Host(roster: "[]", tail: #"{"id":"1-0","from":"a","to":"b","body":"kept"}"# + "\n")
        let failing = FailingSwitch()
        let store = SwarmHiveStore(room: "alpha", client: { failing.failing ? nil : host.client })

        failing.failing = true
        await store.refreshBoard()
        #expect(store.postsError != nil)
        #expect(!store.hasLoadedPosts)

        failing.failing = false
        await store.refreshBoard()
        #expect(store.postsError == nil)
        #expect(store.hasLoadedPosts)
        #expect(store.board.posts.count == 1)

        failing.failing = true
        await store.refreshBoard()
        #expect(store.postsError != nil, "a later failure is shown, and the board it had stays")
        #expect(store.board.posts.count == 1)
    }

    @Test func theBoardsPollKeepsNoMemberStateAndTheCardsPollKeepsNoBoard() async {
        let host = Host(roster: "[]", tail: #"{"id":"1-0","from":"a","to":"b","body":"x"}"# + "\n")
        let store = SwarmHiveStore(room: "alpha", client: { host.client })

        await store.refreshBoard()
        #expect(store.latestPosts.isEmpty, "a Board-only poll accumulates no per-sender state")
        #expect(store.board.posts.count == 1)

        let other = SwarmHiveStore(room: "alpha", client: { host.client })
        await other.refreshPosts()
        #expect(other.board.isEmpty, "the cards' poll does not fill the Board")
        #expect(other.latestPosts["a"] != nil)
    }

    private actor Gate {
        private var open = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if open { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        var isOpen: Bool { open }

        func release() {
            open = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    @Test func aTailReadParkedForARoomCannotPublishIntoTheSameRoomOpenedAgainAfterAnotherRoom() async throws {
        let old = Host(roster: "[]", tail: #"{"id":"1-0","from":"a","to":"b","body":"OLD-ALPHA"}"# + "\n")
        let fresh = Host(roster: "[]", tail: #"{"id":"2-0","from":"a","to":"b","body":"NEW-ALPHA"}"# + "\n")
        let gate = Gate()
        let entered = Gate()
        defer { Task { await gate.release() } }
        let hostID = UUID()
        let defaults = try #require(UserDefaults(suiteName: "swarm-parked-\(UUID())"))
        let calls = Calls()
        let store = SwarmTabStore(
            probe: { _ in true }, defaults: defaults, sleep: { _ in },
            roomsClient: { _ in
                if calls.next() == 1 {
                    await entered.release()
                    await gate.wait()
                    return old.client
                }
                return fresh.client
            },
            makeSession: { id, generation, launch in
                SwarmTerminalStore(hostID: id, generation: generation, launch: launch, runTerminal: { _, _ in })
            })
        store.update([SwarmTabStore.Connection(hostID: hostID, name: "studio", generation: 1)])
        await store.waitForProbes()
        store.setMode(.board, on: hostID)

        store.open(.live(room: "alpha"), on: hostID)
        let first = try #require(store.hiveStore(for: hostID, room: "alpha"))
        let parked = Task { await first.refreshBoard() }
        var waited = 0
        while await !entered.isOpen, waited < 200 {
            try await Task.sleep(for: .milliseconds(25))
            waited += 1
        }
        let didEnter = await entered.isOpen
        try #require(didEnter, "the first alpha's read never reached the rooms client")

        store.closeRoom(on: hostID)
        store.open(.live(room: "beta"), on: hostID)
        store.closeRoom(on: hostID)
        store.open(.live(room: "alpha"), on: hostID)
        let second = try #require(store.hiveStore(for: hostID, room: "alpha"))
        await second.refreshBoard()
        await gate.release()
        await parked.value

        #expect(first !== second)
        #expect(old.asked.filter { $0 == "tail" }.count == 1, "the parked OLD-ALPHA read did not run once: \(old.asked)")
        #expect(first.board.posts.map(\.text) == ["OLD-ALPHA"], "the parked read published to its own store")
        #expect(second.board.posts.map(\.text) == ["NEW-ALPHA"], "the parked read of the first alpha reached the second: \(second.board.posts.map(\.text))")
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    @Test func theNativeBoardReadsItsRoomOnlyWhileTheTabIsShown() async throws {
        let host = Host(roster: "[]", tail: #"{"id":"1-0","from":"a","to":"b","body":"MARKER-BOARD-POST"}"# + "\n")
        let store = SwarmHiveStore(room: "alpha", client: { host.client })
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let hosting = UIHostingController(rootView: SwarmNativeBoardView(store: store, isActive: false, onOpenPost: { _ in }))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        try await Task.sleep(for: .milliseconds(400))
        #expect(!host.asked.contains("tail"), "a board in a tab that is not shown read its room")

        hosting.rootView = SwarmNativeBoardView(store: store, isActive: true, onOpenPost: { _ in })
        var seen: [String] = []
        for _ in 0..<100 {
            window.layoutIfNeeded()
            seen = Self.labels(in: window)
            if seen.contains(where: { $0.contains("MARKER-BOARD-POST") }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(seen.contains { $0.contains("MARKER-BOARD-POST") }, "the shown board lists the post: \(seen)")

        let reads = host.asked.count
        hosting.rootView = SwarmNativeBoardView(store: store, isActive: false, onOpenPost: { _ in })
        try await Task.sleep(for: .milliseconds(6_000))
        #expect(host.asked.count == reads, "the board kept reading after the tab was left")
    }

    @Test func theUnifiedNativeBoardMountsCollectionRowsFilterBarAndRoomComposerInWindow() async throws {
        let host = Host(
            roster: #"[{"agent":"coordinator","present":true,"state":"working","role":"coordinator"},{"agent":"worker","present":true,"state":"working","role":"worker"}]"#,
            tail: [
                #"{"id":"1798848300000-0","from":"coordinator","to":"all","topic":"build","kind":"brief","body":"Plan"}"#,
                #"{"id":"1798848305000-1","from":"worker","to":"@coordinator","topic":"build","kind":"done","reply_to":"1798848300000-0","body":"Done 1798848300000-0"}"#,
            ].joined(separator: "\n") + "\n")
        let store = SwarmHiveStore(source: .live(room: "alpha"), client: { host.client })
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let hosting = UIHostingController(
            rootView: NavigationStack { SwarmNativeBoardView(store: store, isActive: true, onOpenPost: { _ in }) })
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func find<T: UIView>(_ type: T.Type, in view: UIView, where match: (T) -> Bool = { _ in true }) -> T? {
            if let v = view as? T, match(v) { return v }
            for child in view.subviews {
                if let found = find(type, in: child, where: match) { return found }
            }
            return nil
        }

        var list: UICollectionView?
        for _ in 0..<100 {
            window.layoutIfNeeded()
            if let found = find(UICollectionView.self, in: window, where: { $0.accessibilityIdentifier == "swarms.board.list" }),
                found.numberOfItems(inSection: 0) == 2
            {
                list = found
                break
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        let mounted = try #require(list, "native board collection view never populated 2 rows")
        #expect(mounted.numberOfItems(inSection: 0) == 2)
        #expect(
            find(UITextView.self, in: window) != nil || find(UITextField.self, in: window) != nil,
            "live room board should mount the composer input")
    }

    @Test func aFailedPostsReadKeepsTheLastPostsItHad() async {
        let host = Host(roster: "[]", tail: #"{"id":"1-0","from":"a","to":"b","body":"kept"}"# + "\n")
        let failing = FailingSwitch()
        let store = SwarmHiveStore(room: "alpha", client: { failing.failing ? nil : host.client })

        await store.refreshPosts()
        failing.failing = true
        await store.refreshPosts()

        #expect(store.latestPosts["a"]?.body == "kept")
    }

    /// Every accessibility label the mounted view's tree holds, as a test reads a screen. SwiftUI's elements do not
    /// all declare the identification protocol, so cards are told apart by what their combined label says.
    private static func labels(in window: UIWindow) -> [String] {
        var found: [String] = []
        var visited = Set<ObjectIdentifier>()
        func visit(_ element: NSObject) {
            guard visited.insert(ObjectIdentifier(element)).inserted else { return }
            if element.isAccessibilityElement, let label = element.accessibilityLabel, !label.isEmpty { found.append(label) }
            if let children = element.accessibilityElements {
                for case let child as NSObject in children { visit(child) }
            } else {
                let count = element.accessibilityElementCount()
                if count > 0, count != NSNotFound {
                    for index in 0..<count {
                        if let child = element.accessibilityElement(at: index) as? NSObject { visit(child) }
                    }
                }
            }
            (element as? UIView)?.subviews.forEach(visit)
        }
        visit(window)
        return found
    }

    @Test func theMountedCardsListEveryMemberWithItsTaskAndLastPostAndIncludeOnesThatNeverPosted() async throws {
        let host = Host(
            roster: """
                [{"agent":"coordinator","present":true,"state":"working","role":"coordinator","model":"opus"},\
                {"agent":"notify","present":true,"state":"working","role":"worker","track":"agy","doing":"MARKER-TASK-NOTIFY","model":"sonnet"},\
                {"agent":"sol","present":true,"state":"waiting","role":"verifier","doing":"MARKER-TASK-SOL"}]
                """,
            tail: [
                #"{"id":"1-0","from":"notify","to":"coordinator","body":"MARKER-OLD-POST"}"#,
                #"{"id":"2-0","from":"notify","to":"coordinator","body":"MARKER-LAST-POST"}"#,
            ].joined(separator: "\n") + "\n")
        let store = SwarmHiveStore(room: "alpha", client: { host.client })
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(
            rootView: SwarmNativeCardsView(store: store, showTerminalBoard: {}).transaction { $0.animation = nil })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        var seen: [String] = []
        for _ in 0..<200 {
            window.layoutIfNeeded()
            seen = Self.labels(in: window)
            if store.hive != nil, !store.latestPosts.isEmpty, seen.contains(where: { $0.contains("MARKER-LAST-POST") }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(store.hive?.bees.map(\.id).sorted() == ["coordinator", "notify", "sol"], "the mounted view refreshed the roster into its store")
        #expect(store.latestPosts["notify"]?.body == "MARKER-LAST-POST", "the mounted view refreshed the room's posts into its store")
        #expect(!seen.isEmpty, "the mounted view exposed no accessibility elements at all, so no label below can be read")
        let notify = seen.first { $0.contains("MARKER-TASK-NOTIFY") } ?? ""
        #expect(notify.contains("notify"), "the card names the member: \(seen)")
        #expect(notify.contains("MARKER-LAST-POST"), "the card shows the member's last post: \(seen)")
        #expect(!seen.contains { $0.contains("MARKER-OLD-POST") }, "an older post is not the last")
        let sol = seen.first { $0.contains("MARKER-TASK-SOL") } ?? ""
        #expect(sol.contains("sol") && !sol.contains("MARKER-LAST-POST"), "a member who never posted has a card with no post: \(seen)")
        #expect(seen.contains { $0.hasPrefix("coordinator") }, "the coordinator has a card: \(seen)")
    }

    @Test func theMountedSwarmsTabShowsCardsThenTheNativeBoardThenTheTerminalBoardThenCardsAgainAndRemembersTheChoice() async throws {
        let host = Host(
            roster: """
                [{"agent":"coordinator","present":true,"state":"working","role":"coordinator"},\
                {"agent":"notify","present":true,"state":"working","role":"worker","doing":"MARKER-TASK-NOTIFY"}]
                """,
            tail: #"{"id":"1-0","from":"notify","to":"coordinator","body":"MARKER-LAST-POST"}"# + "\n")
        let suite = "swarm-tab-mounted-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hostID = UUID()
        let console = ConsoleStore()
        let store = SwarmTabStore(
            probe: { _ in true }, defaults: defaults, sleep: { _ in }, roomsClient: { _ in host.client },
            makeSession: { id, generation, launch in
                SwarmTerminalStore(hostID: id, generation: generation, launch: launch, runTerminal: { _, _ in })
            })
        console.swarmTab = store
        store.update([SwarmTabStore.Connection(hostID: hostID, name: "studio", generation: 1)])
        await store.waitForProbes()
        store.select(hostID)
        store.setMode(.cards, on: hostID)
        store.open(.live(room: "alpha"), on: hostID)

        let toolSuite = "swarm-tab-terminal-\(UUID())"
        let toolDefaults = try #require(UserDefaults(suiteName: toolSuite))
        defer { toolDefaults.removePersistentDomain(forName: toolSuite) }
        let terminal = TerminalSettings(
            themes: .init(defaults: toolDefaults), zoom: .init(defaults: toolDefaults), fonts: .init(defaults: toolDefaults),
            snippets: .init(defaults: toolDefaults))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(
            rootView: SwarmsTabView(console: console, terminal: terminal, isSelected: true)
                .transaction { $0.animation = nil })
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            store.closeRoom(on: hostID)
        }

        func isCard(_ label: String) -> Bool {
            label.contains("MARKER-TASK-NOTIFY") && label.contains("MARKER-LAST-POST")
        }
        func isBoardKeyRow(_ label: String) -> Bool { label == "Show full keyboard" || label == "Hide full keyboard" }

        func screen(until done: ([String]) -> Bool) async throws -> [String] {
            var seen: [String] = []
            for _ in 0..<200 {
                window.layoutIfNeeded()
                seen = Self.labels(in: window)
                if done(seen) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            return seen
        }

        let cards = try await screen { $0.contains(where: isCard) }
        #expect(cards.contains(where: isCard), "Cards shows the member's task and last post on one card: \(cards)")
        #expect(!cards.contains(where: isBoardKeyRow), "Cards has no terminal key row: \(cards)")
        #expect(cards.contains("Back") && cards.contains("More"), "an open room shows the shared header's Back and More: \(cards)")
        #expect(cards.contains("alpha"), "the header names the room: \(cards)")
        #expect(store.session(for: hostID) == nil, "Cards runs no terminal")

        store.setMode(.board, on: hostID)
        let nativeBoard = try await screen { $0.contains(where: { $0.contains("MARKER-LAST-POST") }) }
        #expect(nativeBoard.contains(where: { $0.contains("MARKER-LAST-POST") }), "Board shows the unified native Markdown board: \(nativeBoard)")
        #expect(!nativeBoard.contains(where: isBoardKeyRow), "Native Board has no terminal key row: \(nativeBoard)")
        #expect(store.session(for: hostID) == nil, "Native Board runs no terminal")

        store.openTerminalBoardFromAnyMode(on: hostID)
        let board = try await screen { $0.contains(where: isBoardKeyRow) }
        #expect(board.contains(where: isBoardKeyRow), "Open in terminal launches the terminal board key row: \(board)")
        #expect(!board.contains(where: isCard), "Terminal board is not the member cards: \(board)")
        #expect(store.session(for: hostID)?.launch.arguments == "--room=alpha board --bell")

        store.closeTerminalBoard(on: hostID)
        let backToNative = try await screen { $0.contains(where: { $0.contains("MARKER-LAST-POST") }) && !$0.contains(where: isBoardKeyRow) }
        #expect(backToNative.contains(where: { $0.contains("MARKER-LAST-POST") }))
        #expect(store.session(for: hostID) == nil)

        store.setMode(.cards, on: hostID)
        let again = try await screen { $0.contains(where: isCard) }
        #expect(again.contains(where: isCard), "Cards come back: \(again)")
        #expect(!again.contains(where: isBoardKeyRow), "the board's key row is gone: \(again)")
        #expect(store.session(for: hostID) == nil)
        let reopened = SwarmTabStore(probe: { _ in true }, defaults: defaults, sleep: { _ in })
        #expect(reopened.mode == .cards, "the choice is remembered")
    }

    @Test func aQuietMembersLastPostSurvivesItsLeavingTheRecentPostsAndADepartedMemberLosesIt() async {
        let first = Host(
            roster: #"[{"agent":"a","present":true,"state":"working","role":"worker"},{"agent":"b","present":true,"state":"working","role":"worker"}]"#,
            tail: #"{"id":"1-0","from":"a","to":"b","body":"a-old"}"# + "\n")
        let later = Host(
            roster: first.roster,
            tail: #"{"id":"2-0","from":"b","to":"a","body":"b-new"}"# + "\n")
        let serving = CurrentHost(first)
        let store = SwarmHiveStore(room: "alpha", client: { serving.host.client })

        await store.refresh()
        await store.refreshPosts()
        serving.host = later
        await store.refreshPosts()

        #expect(store.latestPosts["a"]?.body == "a-old")
        #expect(store.latestPosts["b"]?.body == "b-new")

        serving.host = Host(
            roster: #"[{"agent":"b","present":true,"state":"working","role":"worker"}]"#,
            tail: later.tail)
        await store.refresh()
        await store.refreshPosts()

        #expect(store.latestPosts["a"] == nil)
        #expect(store.latestPosts["b"]?.body == "b-new")
    }

    @Test func aRosterRefreshThatDropsAMemberPrunesTheirPostWithoutAPostsRead() async {
        let roster = #"[{"agent":"a","present":true,"state":"working","role":"worker"},{"agent":"b","present":true,"state":"working","role":"worker"}]"#
        let serving = CurrentHost(Host(roster: roster, tail: #"{"id":"1-0","from":"a","to":"b","body":"a-post"}"# + "\n"))
        let store = SwarmHiveStore(room: "alpha", client: { serving.host.client })

        await store.refresh()
        await store.refreshPosts()
        #expect(store.latestPosts["a"]?.body == "a-post")

        serving.host = Host(
            roster: #"[{"agent":"b","present":true,"state":"working","role":"worker"}]"#, tail: "")
        await store.refresh()

        #expect(store.latestPosts["a"] == nil, "the roster no longer lists a, and no posts read ran after it")
    }

    private final class CurrentHost: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Host
        init(_ host: Host) { value = host }
        var host: Host {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private final class FailingSwitch: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var failing: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }
}
