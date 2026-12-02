import Foundation
import HeelerSSH
import Testing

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

    @Test func aFailedPostsReadKeepsTheLastPostsItHad() async {
        let host = Host(roster: "[]", tail: #"{"id":"1-0","from":"a","to":"b","body":"kept"}"# + "\n")
        let failing = FailingSwitch()
        let store = SwarmHiveStore(room: "alpha", client: { failing.failing ? nil : host.client })

        await store.refreshPosts()
        failing.failing = true
        await store.refreshPosts()

        #expect(store.latestPosts["a"]?.body == "kept")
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
