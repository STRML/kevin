import Foundation
import HeelerSSH
import Synchronization
import Testing

@testable import Heeler

/// A CLI room's native Board: the newest posts the tail returned, joined by what the live watch brings, deduplicated
/// by Redis stream id and kept to a fixed cap.
@Suite("Swarm room board")
struct SwarmRoomBoardTests {
    private func message(_ id: String, from sender: String = "notify", to: String = "coordinator", _ body: String = "text") -> SwarmRoomMessage {
        let json = #"{"id":"\#(id)","from":"\#(sender)","to":"\#(to)","body":"\#(body)"}"#
        return try! JSONDecoder().decode(SwarmRoomMessage.self, from: Data(json.utf8))
    }

    @Test func aTailReadOverlappingTheWatchKeepsEachPostOnceInStreamOrder() {
        var board = SwarmRoomBoard()
        board.merge([message("5-0"), message("6-0"), message("7-0")])
        board.merge([message("7-0"), message("8-0")])
        board.merge([message("6-0")])

        #expect(board.posts.map(\.id) == [.stream("5-0"), .stream("6-0"), .stream("7-0"), .stream("8-0")])
    }

    @Test func streamIdsOrderByTheirNumbersNotTheirText() {
        var board = SwarmRoomBoard()
        board.merge([message("1000-0"), message("999-0"), message("1000-10"), message("1000-2")])

        #expect(board.posts.map(\.id) == [.stream("999-0"), .stream("1000-0"), .stream("1000-2"), .stream("1000-10")])
    }

    @Test func theCapKeepsTheNewestPosts() {
        var board = SwarmRoomBoard(cap: 3)
        board.merge((1...5).map { message("\($0)-0") })

        #expect(board.posts.map(\.id) == [.stream("3-0"), .stream("4-0"), .stream("5-0")])
        board.merge([message("6-0")])
        #expect(board.posts.map(\.id) == [.stream("4-0"), .stream("5-0"), .stream("6-0")])
    }

    @Test func aPostOlderThanTheCapAfterTheCapWasReachedIsNotReadmitted() {
        var board = SwarmRoomBoard(cap: 2)
        board.merge([message("5-0"), message("6-0")])
        board.merge([message("1-0")])

        #expect(board.posts.map(\.id) == [.stream("5-0"), .stream("6-0")])
    }

    @Test func aPostMapsItsSenderRecipientsAndBodyAndHasNoCitationsOrMarksUntilTheCliSaysSo() throws {
        var board = SwarmRoomBoard()
        board.merge([message("5-0", from: "sol", to: "@notify,@taps", "Reviewed #3"), message("6-0", to: "")])

        let first = try #require(board.posts.first)
        #expect(first.author == "sol")
        #expect(first.recipients == "@notify,@taps")
        #expect(first.text == "Reviewed #3")
        #expect(first.cited.isEmpty)
        #expect(!first.isDone && !first.isStall && first.time == nil && first.channel == nil)
        #expect(board.posts[1].recipients == nil, "an empty recipient list is no recipients")
    }

    @Test func aMebibytePostKeepsOnlyAPreviewAndAFullBoardOfThemStaysSmall() {
        let body = String(repeating: "x", count: 1_048_576)
        var board = SwarmRoomBoard(cap: 20)
        board.merge((1...40).map { message("\($0)-0", body) })

        #expect(board.posts.count == 20)
        let bytes = board.posts.reduce(0) { $0 + $1.text.utf8.count }
        #expect(bytes <= 20 * SwarmPost.previewLimit, "retained \(bytes) bytes of post text")
        #expect(board.posts.allSatisfy { $0.text.hasSuffix("…") })
    }

    @Test(arguments: ["\u{1F600}", "e\u{0301}", "\u{4E2D}"])
    func thePreviewBudgetsUTF8BytesAndCutsOnAScalarBoundaryWhateverTheCharacter(unit: String) {
        let body = String(repeating: unit, count: 5_000)
        var board = SwarmRoomBoard()
        board.merge([message("1-0", body)])

        let text = board.posts[0].text
        #expect(text.utf8.count <= SwarmPost.previewLimit, "\(text.utf8.count) bytes for \(unit.unicodeScalars.map(\.value))")
        #expect(text.hasSuffix("…"))
        #expect(!text.unicodeScalars.contains("\u{FFFD}"), "a scalar was cut in half")
    }

    @Test func oneCharacterMadeOfThousandsOfCombiningMarksStillFitsTheBudget() {
        let body = "e" + String(repeating: "\u{0301}", count: 600_000)
        var board = SwarmRoomBoard()
        board.merge([message("1-0", body)])

        #expect(board.posts[0].text.utf8.count <= SwarmPost.previewLimit)
    }

    @Test func idsThatAreNotNumberedSortBeforeNumberedOnesAndNumbersBeyondIntRangeStillOrder() {
        var board = SwarmRoomBoard()
        board.merge([message("18446744073709551615-0"), message("odd"), message("5-0")])

        #expect(board.posts.map(\.id) == [.stream("odd"), .stream("5-0"), .stream("18446744073709551615-0")])
    }

    @Test func structuredCLIFieldsMapTopicKindTimestampAndResolvableCitations() throws {
        let json1 = #"{"id":"1798848302826-0","from":"coordinator","to":"all","topic":"build","kind":"brief","body":"Kickoff"}"#
        let json2 = #"{"id":"1798848305000-1","from":"worker","to":"@coordinator","topic":"build","kind":"done","reply_to":"1798848302826-0","body":"Finished 1798848302826-0 and noted 9999999999999-9"}"#
        let json3 = #"{"id":"1798848309000-2","from":"worker","to":"@coordinator","kind":"stall","body":"Blocked"}"#
        let m1 = try JSONDecoder().decode(SwarmRoomMessage.self, from: Data(json1.utf8))
        let m2 = try JSONDecoder().decode(SwarmRoomMessage.self, from: Data(json2.utf8))
        let m3 = try JSONDecoder().decode(SwarmRoomMessage.self, from: Data(json3.utf8))

        var board = SwarmRoomBoard()
        board.merge([m1, m2, m3])

        let p1 = board.posts[0]
        let p2 = board.posts[1]
        let p3 = board.posts[2]
        #expect(p1.isBrief && !p1.isDone && !p1.isStall)
        #expect(p1.channel == "build")
        #expect(p1.time != nil)
        #expect(p2.isDone && !p2.isStall && !p2.isBrief)
        #expect(p2.cited.contains(.stream("1798848302826-0")))
        #expect(p2.resolvedCitations(in: board.knownIDs) == [.stream("1798848302826-0")])
        #expect(p3.isStall && !p3.isDone)

        let options = SwarmPostFilter.options(posts: board.posts, includesCountsOnLoaded: true)
        #expect(options.contains { $0.filter == .done && $0.count == 1 })
        #expect(options.contains { $0.filter == .stall && $0.count == 1 })
        #expect(options.contains { $0.filter == .channel("build") })
    }

    @MainActor
    @Test func boundedOlderPostExpansionMergesIdempotentlyAndRevertsOnFailure() async throws {
        let initial = (1...100).map { #"{"id":"1798848300000-\#($0)","from":"a","to":"all","body":"p\#($0)"}"# }
        let expanded = (1...140).map { #"{"id":"1798848300000-\#($0)","from":"a","to":"all","body":"p\#($0)"}"# }
        let state = ExpansionRig(initial: initial.joined(separator: "\n"), expanded: expanded.joined(separator: "\n"))
        let store = SwarmHiveStore(source: .live(room: "alpha"), client: { state.client })

        await store.refreshBoard()
        #expect(store.board.posts.count == 100)
        #expect(store.tailLimit == 100)
        #expect(store.canLoadOlderPosts)

        state.setFailNext(true)
        let failedAdded = await store.loadOlderPosts()
        #expect(failedAdded == 0)
        #expect(store.tailLimit == 100, "failed expansion must restore previous tail limit")

        state.setFailNext(false)
        let added = await store.loadOlderPosts()
        #expect(added == 40)
        #expect(store.tailLimit == 200)
        #expect(store.board.posts.count == 140)
        #expect(!store.canLoadOlderPosts, "returned fewer than 200 so no more older posts remain")
    }

    @MainActor
    @Test func archivedRoomReadsViaTailArchiveAndRefusesPosting() async throws {
        let rig = ArchiveRig()
        let store = SwarmHiveStore(source: .archived(id: "alpha:1798848300000"), client: { rig.client })

        #expect(store.isArchived)
        #expect(!store.canPost)
        await store.refreshBoard()
        #expect(store.board.posts.count == 1)
        #expect(rig.recordedCommands.contains { $0.contains("--archive='alpha:1798848300000'") })

        let countBefore = rig.recordedCommands.count
        await #expect(throws: SwarmRoomsError.roomUnavailable) {
            try await store.sendMessage(recipients: "all", body: "blocked")
        }
        #expect(rig.recordedCommands.count == countBefore, "archived room send must issue zero commands")
    }

    @MainActor
    @Test func roomStoreBroadcastsAndTargetsSpecificMembersAndRejectsBlankRecipient() async throws {
        let rig = ArchiveRig()
        let store = SwarmHiveStore(source: .live(room: "alpha"), client: { rig.client })

        await #expect(throws: SwarmRoomsError.invalidPost) {
            try await store.sendMessage(recipients: "   ", body: "must not broadcast")
        }
        #expect(rig.recordedCommands.isEmpty, "blank recipient must send nothing")

        try await store.sendMessage(recipients: "@all", body: "hello room")
        try await store.sendMessage(recipients: "@worker", body: "check status")
        #expect(rig.recordedCommands.contains { $0.contains("--to='all'") })
        #expect(rig.recordedCommands.contains { $0.contains("--to='@worker'") })

        #expect(SwarmRoomComposerBar.isRecipientAvailable("all", in: ["all"]))
        #expect(SwarmRoomComposerBar.isRecipientAvailable("worker", in: ["all", "worker"]))
        #expect(!SwarmRoomComposerBar.isRecipientAvailable("worker", in: ["all"]), "dropped member must not implicitly fall back to @all")
    }

    private final class ExpansionRig: Sendable {
        let initial: String
        let expanded: String
        private let failNext = Mutex(false)
        init(initial: String, expanded: String) {
            self.initial = initial
            self.expanded = expanded
        }
        func setFailNext(_ value: Bool) {
            failNext.withLock { $0 = value }
        }
        var client: SwarmRoomsClient {
            SwarmRoomsClient(
                execute: { command, _, _ in
                    if self.failNext.withLock({ $0 }) {
                        return SSHExecResult(stdout: Data(), stderr: Data(), exitStatus: 1, reachedEOF: true)
                    }
                    let body = command.contains("-n 200") ? self.expanded : self.initial
                    return SSHExecResult(stdout: Data(body.utf8), stderr: Data(), exitStatus: 0, reachedEOF: true)
                },
                openWatch: { _ in throw SwarmRoomsError.notStarted })
        }
    }

    private final class ArchiveRig: Sendable {
        private let commands = Mutex<[String]>([])
        var recordedCommands: [String] {
            commands.withLock { $0 }
        }
        var client: SwarmRoomsClient {
            SwarmRoomsClient(
                execute: { command, _, _ in
                    self.commands.withLock { $0.append(command) }
                    if command.contains("--json rooms") {
                        return SSHExecResult(
                            stdout: Data(#"[{"room":"alpha","title":"Alpha","present":1,"messages":1}]"#.utf8),
                            stderr: Data(), exitStatus: 0, reachedEOF: true)
                    }
                    if command.contains("--json tail") {
                        return SSHExecResult(
                            stdout: Data(#"{"id":"1798848300000-0","from":"a","to":"all","body":"archived post"}"#.utf8),
                            stderr: Data(), exitStatus: 0, reachedEOF: true)
                    }
                    return SSHExecResult(stdout: Data(), stderr: Data(), exitStatus: 0, reachedEOF: true)
                },
                openWatch: { _ in throw SwarmRoomsError.notStarted })
        }
    }
}
