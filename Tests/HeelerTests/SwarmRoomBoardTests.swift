import Foundation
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

    @Test func resetEmptiesTheBoard() {
        var board = SwarmRoomBoard()
        board.merge([message("5-0")])
        board.reset()

        #expect(board.posts.isEmpty)
        #expect(board.isEmpty)
    }
}
