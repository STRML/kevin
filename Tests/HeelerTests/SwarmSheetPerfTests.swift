import Foundation
import Testing

@testable import Heeler

/// the user's crash: the Chat swarm board sheet for a long room, a main thread the watchdog killed. The
/// board's rows are rebuilt on every change of the chat, so what they cost must not follow the
/// length of the posts. Every case prints one `TIMING` line; the growth checks are ratios, so they hold
/// on any machine, with a small floor against clock noise.
@MainActor
@Suite("Swarm sheet cost", .serialized)
struct SwarmSheetPerfTests {
    private static let swarmID = "perf-swarm"

    // MARK: Measuring

    private static func milliseconds(reps: Int = 5, _ work: () -> Void) -> Double {
        var best = Double.infinity
        for _ in 0..<reps {
            let start = ContinuousClock.now
            work()
            let elapsed = ContinuousClock.now - start
            best = min(best, Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000)
        }
        return best
    }

    private func buildState(_ model: ChatSwarmBoardModel, _ posts: [AgySwarmSnapshot.BoardMessage]) {
        _ = model.buildState(
            swarmID: Self.swarmID, filter: .all, posts: posts, knownSeqs: Set(posts.map(\.seq)),
            highlightedSeq: nil)
    }

    private func steadyMilliseconds(_ posts: [AgySwarmSnapshot.BoardMessage]) -> Double {
        let model = ChatSwarmBoardModel()
        buildState(model, posts)
        return Self.milliseconds { buildState(model, posts) }
    }

    private func totalKB(_ posts: [AgySwarmSnapshot.BoardMessage]) -> Int {
        posts.reduce(0) { $0 + $1.text.utf8.count } / 1024
    }

    // MARK: Growth

    @Test func theCostOfRebuildingTheBoardRowsDoesNotFollowTheLengthOfThePosts() {
        var costs: [Int: Double] = [:]
        for scale in [1, 2, 4, 8] {
            let posts = SwarmPerfFixture.posts(count: 70, bodyBytes: 2_800 * scale)
            costs[scale] = steadyMilliseconds(posts)
            print("TIMING swarm.buildState posts=70 bodyScale=\(scale) totalKB=\(totalKB(posts)) ms=\(costs[scale] ?? 0)")
        }
        let first = costs[1] ?? 0
        let last = costs[8] ?? 0
        #expect(last <= first * 2.5 + 2, "x8 bodies cost \(last) ms against \(first) ms at x1")
    }

    @Test func theCostPerPostDoesNotGrowWithThePostCount() {
        var perPost: [Int: Double] = [:]
        for count in [285, 570, 1_354] {
            let posts = SwarmPerfFixture.posts(count: count, bodyBytes: 3_000)
            let milliseconds = steadyMilliseconds(posts)
            perPost[count] = milliseconds / Double(count)
            print("TIMING swarm.buildState posts=\(count) bodyScale=1 totalKB=\(totalKB(posts)) ms=\(milliseconds)")
        }
        let first = perPost[285] ?? 0
        let last = perPost[1_354] ?? 0
        #expect(last <= first * 1.6 + 0.01, "per post: \(last) ms at 1,354 posts against \(first) ms at 285")
    }

    @Test func aPostArrivingWhileTheSheetIsOpenCostsAboutOneMoreRebuild() {
        let posts = SwarmPerfFixture.posts(count: 285, bodyBytes: 3_000)
        let model = ChatSwarmBoardModel()
        buildState(model, posts)
        let steady = Self.milliseconds { buildState(model, posts) }
        let grown = posts + SwarmPerfFixture.posts(count: 286, bodyBytes: 12_000).suffix(1)
        let arrival = Self.milliseconds(reps: 1) { buildState(model, grown) }
        print("TIMING swarm.newPost posts=285 steadyMs=\(steady) arrivalMs=\(arrival)")
        #expect(arrival <= steady * 3 + 5)
    }

    @Test func openingTheHeelerCmuxRoomColdStaysUnderTheMainThreadStepBudget() {
        let posts = SwarmPerfFixture.posts(count: 1_354, bodyBytes: 3_000)
        let model = ChatSwarmBoardModel()
        let cold = Self.milliseconds(reps: 1) { buildState(model, posts) }
        print("TIMING swarm.open posts=1354 totalKB=\(totalKB(posts)) ms=\(cold)")
        #expect(cold < 250)
    }

    @Test func filteringToOneChannelCostsNoMoreThanTheWholeBoard() {
        let posts = SwarmPerfFixture.posts(count: 285, bodyBytes: 12_000)
        let model = ChatSwarmBoardModel()
        buildState(model, posts)
        let channel = posts.filter { ChatSwarmBoardFilter.channel("perf").matches($0) }
        let all = Self.milliseconds { buildState(model, posts) }
        let filtered = Self.milliseconds(reps: 1) {
            _ = model.buildState(
                swarmID: Self.swarmID, filter: .channel("perf"), posts: channel,
                knownSeqs: Set(posts.map(\.seq)), highlightedSeq: nil)
        }
        print("TIMING swarm.filter posts=285 bodyKB=12 allMs=\(all) channelMs=\(filtered)")
        #expect(filtered <= all * 2 + 5)
    }

    // MARK: The preview every row and cell reads

    @Test func aPostKeepsOnlyTheStartOfItsPreviewAndNeverTheWholeBody() {
        for post in SwarmPerfFixture.posts(count: 20, bodyBytes: 12_000) {
            #expect(post.singleLinePreview.count <= AgySwarmSnapshot.BoardMessage.previewLimit)
            #expect(!post.singleLinePreview.contains("\n"))
        }
    }

    @Test func thePreviewIsTheStartOfWhatSplittingOnWhitespaceAndJoiningGives() {
        let pieces = [
            "alpha", "  ", "\n", "\t", "beta\u{00A0}gamma", "\u{2028}", "e\u{0301}", "😀", "👨‍👩‍👧", "x", "  \n  ",
            "```", "|", "#12", "@coordinator",
        ]
        var rng = SwarmPerfFixture.Generator(state: 7)
        for round in 0..<400 {
            let text = (0..<(round % 90)).map { _ in pieces[rng.next(pieces.count)] }.joined(separator: rng.next(2) == 0 ? "" : " ")
            let naive = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            #expect(
                AgySwarmSnapshot.BoardMessage.singleLine(text, limit: 600) == String(naive.prefix(600)),
                "round \(round)")
            #expect(
                AgySwarmSnapshot.BoardMessage.singleLine(text, limit: 13) == String(naive.prefix(13)),
                "round \(round), limit 13")
        }
    }
}
