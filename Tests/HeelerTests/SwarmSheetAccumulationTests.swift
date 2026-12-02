import Foundation
import Testing

@testable import Heeler

/// the user's phone got slow and was then killed while the Chat swarm board sheet stayed open. The chat
/// refreshes the board every second or four, so what the open sheet holds and spends per refresh must
/// stay flat: this keeps a 285-post board open through 120 refreshes of the real follower and the
/// real board model, and fails when a cycle costs more, or the process holds more, the longer it runs.
@MainActor
@Suite("Swarm sheet kept open", .serialized)
struct SwarmSheetAccumulationTests {
    private static let root = "/home/dev/.gemini/antigravity-cli"
    private static let coordinatorID = "48193a76-cd29-4463-9c08-1cf07508f016"
    private static let workerID = "83ccc706-d98a-4c67-86d0-94f0b02dede6"
    private static let swarmID = coordinatorID
    private static let baseDate = Date(timeIntervalSince1970: 1_780_000_020)
    private static let cycles = 120
    private static let window = 20
    private static let postCount = 285
    private static let appendEvery = 10

    private struct Cycle {
        var milliseconds: Double
        var pollMilliseconds: Double
        var compareMilliseconds: Double
        var modelStepMilliseconds: Double
        var settleMilliseconds: Double
        var posts: Int
        var parsed: Int
        var rows: Int
        var heights: Int
        var parseJobs: Int
        var footprint: UInt64
    }

    private static var swarmDirectory: String {
        "\(root)/brain/\(coordinatorID)/.system_generated/swarm"
    }

    private static func boardLine(_ post: AgySwarmSnapshot.BoardMessage) -> String {
        let object: [String: Any] = [
            "seq": post.seq, "agent": post.agent, "text": post.text, "time": post.time, "channel": post.channel,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    private static func workerStep(_ index: Int) -> String {
        #"{"step_index":\#(index),"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"read_file","args":{"Path":"\"/repo/F\#(index).swift\""}}]}"#
            + "\n"
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }

    private static func footprint() -> UInt64 {
        #if DEBUG && targetEnvironment(simulator)
            do { return try ProcessMemorySample.current().footprintBytes } catch {
                Issue.record("the process footprint could not be read: \(error)")
                return 0
            }
        #else
            return 0
        #endif
    }

    private static func parseJobs(of model: ChatSwarmBoardModel) -> Int {
        #if DEBUG
            return model.sheetActivity.parseJobsStarted
        #else
            return 0
        #endif
    }

    private static func mean<T: BinaryInteger>(_ values: ArraySlice<T>) -> Double {
        values.isEmpty ? 0 : Double(values.reduce(0) { $0 + Double($1) }) / Double(values.count)
    }

    private static func mean(_ values: ArraySlice<Double>) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    private func keepTheSheetOpen(cycles: Int = SwarmSheetAccumulationTests.cycles) async throws -> [Cycle] {
        let posts = SwarmPerfFixture.posts(count: Self.postCount + cycles / Self.appendEvery + 1, bodyBytes: 3_000)
        let files = VirtualHostFiles()
        await files.write(
            """
            {"title":"Perf","members":{
              "coordinator":{"conversation_id":"\(Self.coordinatorID)","role":"coordinator","wake_mode":"anything"},
              "worker-1":{"conversation_id":"\(Self.workerID)","role":"worker","wake_mode":"mentions","last_read_seq":1}}}
            """,
            at: "\(Self.swarmDirectory)/members.json")
        var board = posts.prefix(Self.postCount).map(Self.boardLine).joined()
        await files.write(board, at: "\(Self.swarmDirectory)/board.jsonl")
        var transcript = Self.workerStep(1)
        let transcriptPath = "\(Self.root)/brain/\(Self.workerID)/.system_generated/logs/transcript.jsonl"
        await files.write(transcript, at: transcriptPath)

        var follower = AgySwarmFollower()
        let model = ChatSwarmBoardModel()
        var held: AgySwarmSnapshot?
        var nextPost = Self.postCount
        var step = 1
        var recorded: [Cycle] = []

        for cycle in 0..<(cycles + 8) {
            if cycle >= 8, (cycle - 8) % Self.appendEvery == 0, nextPost < posts.count {
                board += Self.boardLine(posts[nextPost])
                nextPost += 1
                await files.write(board, at: "\(Self.swarmDirectory)/board.jsonl")
            }
            step += 1
            transcript += Self.workerStep(step)
            await files.write(transcript, at: transcriptPath)

            let start = ContinuousClock.now
            var phase = start
            let polled = await follower.poll(
                root: Self.root, coordinatorID: Self.coordinatorID, hasSwarmHint: true,
                files: files.hostFiles(), at: Self.baseDate.addingTimeInterval(Double(cycle)),
                isCancellation: { @Sendable _ in false })
            let next = try #require(polled)
            let pollMilliseconds = Self.milliseconds(since: phase)
            phase = ContinuousClock.now
            if next != held { held = next }
            let compareMilliseconds = Self.milliseconds(since: phase)
            phase = ContinuousClock.now
            model.warm(swarm: next)
            let tail = Array(next.boardPosts.suffix(30))
            model.ensureBlocks(swarmID: Self.swarmID, posts: tail)
            _ = model.buildState(
                swarmID: Self.swarmID, filter: .all, posts: next.boardPosts, knownSeqs: next.knownPostSeqs,
                highlightedSeq: nil)
            for post in tail { model.recordMeasuredHeight(ChatMeasuredHeight(height: 120, width: 390, contentSizeCategory: "large", revision: 1), for: post.seq) }
            model.forgetMeasuredHeights(keeping: Set(next.boardPosts.map(\.seq)))
            let modelStepMilliseconds = Self.milliseconds(since: phase)
            phase = ContinuousClock.now
            await model.settled()
            let settleMilliseconds = Self.milliseconds(since: phase)
            let elapsed = ContinuousClock.now - start

            guard cycle >= 8 else { continue }
            let counts = model.cacheCounts
            recorded.append(
                Cycle(
                    milliseconds: Double(elapsed.components.attoseconds) / 1e15
                        + Double(elapsed.components.seconds) * 1000,
                    pollMilliseconds: pollMilliseconds, compareMilliseconds: compareMilliseconds,
                    modelStepMilliseconds: modelStepMilliseconds, settleMilliseconds: settleMilliseconds,
                    posts: next.boardPosts.count, parsed: counts.parsed, rows: counts.rows,
                    heights: counts.heights, parseJobs: Self.parseJobs(of: model), footprint: Self.footprint()))
        }
        return recorded
    }

    @Test func aBoardWhoseWindowMovesOnHoldsOnlyThePostsItShowsNow() async throws {
        let window = 285
        let step = 5
        let posts = SwarmPerfFixture.posts(count: window + step * Self.cycles, bodyBytes: 3_000)
        let model = ChatSwarmBoardModel()
        var heldRows = 0
        var heldParsed = 0
        var heldHeights = 0
        var lastKnown: Set<Int> = []
        for cycle in 0...Self.cycles {
            let live = Array(posts[(cycle * step)..<(cycle * step + window)])
            let known = Set(live.map(\.seq))
            lastKnown = known
            model.ensureBlocks(swarmID: Self.swarmID, posts: Array(live.suffix(30)))
            _ = model.buildState(
                swarmID: Self.swarmID, filter: .all, posts: live, knownSeqs: known, highlightedSeq: nil)
            for post in live.suffix(30) {
                model.recordMeasuredHeight(
                    ChatMeasuredHeight(height: 120, width: 390, contentSizeCategory: "large", revision: 1), for: post.seq)
            }
            model.forgetMeasuredHeights(keeping: known)
            await model.settled()
            let counts = model.cacheCounts
            (heldRows, heldParsed, heldHeights) = (counts.rows, counts.parsed, counts.heights)
        }
        print("GROWTH swarm.window cycles=\(Self.cycles) live=\(window) rows=\(heldRows) parsed=\(heldParsed) heights=\(heldHeights)")
        #expect(heldRows <= window, "rows memoised: \(heldRows) for a window of \(window)")
        #expect(heldParsed <= window, "parsed posts held: \(heldParsed) for a window of \(window)")
        #expect(heldHeights <= window, "heights held: \(heldHeights) for a window of \(window)")
        let held = model.cachedPostSeqs
        #expect(held.rows.isSubset(of: lastKnown), "rows held for posts outside the window: \(held.rows.subtracting(lastKnown).count)")
        #expect(held.parsed.isSubset(of: lastKnown), "parsed posts held outside the window: \(held.parsed.subtracting(lastKnown).count)")
        #expect(held.heights.isSubset(of: lastKnown), "heights held outside the window: \(held.heights.subtracting(lastKnown).count)")
    }

    @Test func aSnapshotAloneMovesTheBoardWindowWithoutABuildOfTheRows() async throws {
        let window = 100
        let shift = 40
        let posts = SwarmPerfFixture.posts(count: window + shift, bodyBytes: 1_500)
        let model = ChatSwarmBoardModel()
        let first = Array(posts[0..<window])
        let departing = Set(first.prefix(shift).map(\.seq))
        let height = ChatMeasuredHeight(height: 120, width: 390, contentSizeCategory: "large", revision: 1)
        model.ensureBlocks(swarmID: Self.swarmID, posts: Array(first.prefix(shift)))
        _ = model.buildState(
            swarmID: Self.swarmID, filter: .all, posts: first, knownSeqs: Set(first.map(\.seq)), highlightedSeq: nil)
        for post in first.prefix(shift) { model.recordMeasuredHeight(height, for: post.seq) }
        await model.settled()
        let seeded = model.cachedPostSeqs
        #expect(departing.isSubset(of: seeded.parsed), "the departing posts were not parsed before the move")
        #expect(departing.isSubset(of: seeded.heights), "the departing posts had no height before the move")
        #expect(seeded.rows.count == window)

        let second = Array(posts[shift..<(window + shift)])
        let snapshot = AgySwarmSnapshot(
            id: Self.swarmID, title: "Swarm", head: second.count, members: [], messages: second, boardRevision: 2,
            channels: [], systemAlerts: [], overview: nil, isLive: true)
        model.warm(swarm: snapshot)
        await model.settled()
        let known = Set(second.map(\.seq))
        let held = model.cachedPostSeqs
        #expect(held.rows.isDisjoint(with: departing), "rows held for departed posts: \(held.rows.intersection(departing).count)")
        #expect(held.parsed.isDisjoint(with: departing), "parsed posts held for departed posts: \(held.parsed.intersection(departing).count)")
        #expect(held.heights.isDisjoint(with: departing), "heights held for departed posts: \(held.heights.intersection(departing).count)")
        #expect(held.rows.isSubset(of: known))

        for seq in departing { model.recordMeasuredHeight(height, for: seq) }
        #expect(model.cachedPostSeqs.heights.isDisjoint(with: departing), "a late height record for a departed post was kept")
    }

    @Test func aBoardKeptOpenThroughManyRefreshesStaysFlat() async throws {
        let cycles = try await keepTheSheetOpen()
        let early = cycles.prefix(Self.window)
        let late = cycles.suffix(Self.window)

        let earlyMs = Self.mean(early.map(\.milliseconds)[...])
        let lateMs = Self.mean(late.map(\.milliseconds)[...])
        let earlyBytes = Self.mean(early.map(\.footprint)[...])
        let lateBytes = Self.mean(late.map(\.footprint)[...])
        let growthMB = (lateBytes - earlyBytes) / 1_048_576
        let slope = (lateBytes - earlyBytes) / Double(cycles.count - Self.window)

        for index in stride(from: 0, to: cycles.count, by: 20) {
            let cycle = cycles[index]
            print(
                "TIMING swarm.open.cycle n=\(index) ms=\(cycle.milliseconds) pollMs=\(cycle.pollMilliseconds) "
                    + "compareMs=\(cycle.compareMilliseconds) modelStepMs=\(cycle.modelStepMilliseconds) settleWallMs=\(cycle.settleMilliseconds) posts=\(cycle.posts) "
                    + "parsed=\(cycle.parsed) rows=\(cycle.rows) heights=\(cycle.heights) parseJobs=\(cycle.parseJobs) footprintMB=\(cycle.footprint / 1_048_576)"
            )
        }
        let polls = Self.mean(cycles.map(\.pollMilliseconds)[...])
        let compares = Self.mean(cycles.map(\.compareMilliseconds)[...])
        let modelSteps = Self.mean(cycles.map(\.modelStepMilliseconds)[...])
        let settles = Self.mean(cycles.map(\.settleMilliseconds)[...])
        print(
            "TIMING swarm.open.split meanPollMs=\(polls) meanCompareMs=\(compares) meanModelStepMs=\(modelSteps) "
                + "meanSettleWallMs=\(settles)")
        print("GROWTH swarm.open cycles=\(cycles.count) earlyMs=\(earlyMs) lateMs=\(lateMs) footprintGrowthMB=\(growthMB) bytesPerCycle=\(slope)")

        let last = try #require(cycles.last)
        #expect(lateMs <= earlyMs * 1.5 + 5, "a refresh costs \(lateMs) ms late against \(earlyMs) ms early")
        #expect(growthMB <= 16, "the process holds \(growthMB) MB more after \(cycles.count) refreshes")
        #expect(last.posts == Self.postCount + cycles.count / Self.appendEvery, "posts held: \(last.posts)")
        let appended = cycles.count / Self.appendEvery + 1
        let jobs = last.parseJobs - (cycles.first?.parseJobs ?? 0)
        #expect(jobs <= appended * 2, "\(jobs) parse jobs started over \(cycles.count) refreshes that appended \(appended) posts")
        #expect(settles <= 10, "a refresh that parses nothing new waits \(settles) ms on the parse task")
        #expect(last.rows <= last.posts, "rows memoised: \(last.rows) for \(last.posts) posts")
        #expect(last.parsed <= last.posts, "parsed posts held: \(last.parsed) for \(last.posts) posts")
        #expect(last.heights <= last.posts, "heights held: \(last.heights) for \(last.posts) posts")
    }
}
