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

    @Test func resetEmptiesTheBoard() {
        var board = SwarmRoomBoard()
        board.merge([message("5-0")])
        board.reset()

        #expect(board.posts.isEmpty)
        #expect(board.isEmpty)
    }
}
