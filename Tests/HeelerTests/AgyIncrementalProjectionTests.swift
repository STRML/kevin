import Foundation
import Testing

@testable import Heeler

/// Chat projects every step it holds again each time agy writes one. A long conversation's tool rows are the cost of
/// that, so a step must not make the reducer rebuild rows it already built, and the rows it does reuse must be the ones
/// a projection from scratch would build.
@Suite("Antigravity incremental projection")
struct AgyIncrementalProjectionTests {
    static let fixtures = ["approvals", "core-turns", "fork-head", "tasks-question-compact", "written-for-tests"]
    private static let activities: [ChatAgentActivity] = [.working, .idle, .blocked, .working, .idle, .unknown]

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }

    @Test(arguments: AgyIncrementalProjectionTests.fixtures)
    func aProjectionKeptAcrossAppendsEqualsOneBuiltFromScratch(fixture: String) throws {
        let all = try ChatFixture.lines("agy/\(fixture).jsonl")
        var kept = AgyTranscriptReducer()
        var seen: [ChatLine] = []
        for (index, line) in all.enumerated() {
            kept.append([line])
            seen.append(line)
            for activity in [Self.activities[index % Self.activities.count], Self.activities[(index + 3) % Self.activities.count]] {
                let context = ChatProjectionContext(windowStart: 0, activity: activity)
                var fresh = AgyTranscriptReducer()
                fresh.append(seen)
                #expect(kept.transcript(context) == fresh.transcript(context), "\(fixture) after line \(index), \(activity)")
            }
        }
    }

    @Test(arguments: fixtures)
    func olderStepsPrependedAfterAProjectionLeaveItEqualToOneBuiltFromScratch(fixture: String) throws {
        let all = try ChatFixture.lines("agy/\(fixture).jsonl")
        for cut in stride(from: 1, to: all.count, by: 3) {
            var kept = AgyTranscriptReducer()
            kept.append(Array(all[cut...]))
            _ = kept.transcript(ChatProjectionContext(windowStart: all[cut].offset, activity: .working))
            kept.prepend(Array(all[..<cut]))
            var fresh = AgyTranscriptReducer()
            fresh.append(all)
            for activity in [ChatAgentActivity.working, .idle] {
                let context = ChatProjectionContext(windowStart: 0, activity: activity)
                #expect(kept.transcript(context) == fresh.transcript(context), "\(fixture) cut at line \(cut), \(activity)")
            }
        }
    }

    @Test func anAppendedStepCostsAFractionOfTheFirstProjectionOfALongConversation() {
        var conversation = AgySyntheticTranscript()
        var framer = JSONLLineFramer(startOffset: 0)
        var reducer = AgyTranscriptReducer()
        let data = conversation.conversation(steps: 1_500)
        var offset = UInt64(data.count)
        reducer.append(framer.append(data))
        let context = ChatProjectionContext(windowStart: 0, activity: .working)

        let coldStart = ContinuousClock.now
        let cold = reducer.transcript(context)
        let coldMilliseconds = Self.milliseconds(since: coldStart)

        var warmMilliseconds = Double.infinity
        for chunk in conversation.tail(steps: 5) {
            var next = JSONLLineFramer(startOffset: offset)
            offset += UInt64(chunk.count)
            reducer.append(next.append(chunk))
            let start = ContinuousClock.now
            _ = reducer.transcript(context)
            warmMilliseconds = min(warmMilliseconds, Self.milliseconds(since: start))
        }
        print("TIMING agy.project entries=\(cold.entries.count) coldMs=\(coldMilliseconds) warmMs=\(warmMilliseconds)")
        #expect(cold.entries.count >= 1_500)
        #expect(
            warmMilliseconds <= coldMilliseconds * 0.2,
            "a projection after one appended step took \(warmMilliseconds) ms against \(coldMilliseconds) ms for the first")
    }

    // MARK: Written again, copied, dropped

    private static let edits: [(old: String, new: String)] = [
        ("--filter T", "--filter U"), ("/work/proj/src/f", "/work/proj/src/g"), ("needle", "noodle"),
        ("Completed At: 2026-11-08T00:20:12", "Completed At: 2026-11-08T00:20:13"),
    ]

    /// The same line with text of the same length changed, so it holds the same offsets and lengths.
    private static func edited(_ line: ChatLine) -> ChatLine {
        var data = line.data
        for edit in edits {
            guard let range = data.range(of: Data(edit.old.utf8)) else { continue }
            data.replaceSubrange(range, with: Data(edit.new.utf8))
        }
        return ChatLine(offset: line.offset, length: line.length, data: data)
    }

    private static func conversationLines(steps: Int) -> [ChatLine] {
        var conversation = AgySyntheticTranscript()
        var framer = JSONLLineFramer(startOffset: 0)
        return framer.append(conversation.conversation(steps: steps))
    }

    static func projected(_ lines: [ChatLine], activity: ChatAgentActivity = .working) -> ChatTranscript {
        var reducer = AgyTranscriptReducer()
        reducer.append(lines)
        return reducer.transcript(ChatProjectionContext(windowStart: 0, activity: activity))
    }

    @Test func aStepWrittenAgainWithTheSameOffsetAndLengthShowsWhatItNowSays() {
        let original = Self.conversationLines(steps: 300)
        let rewritten = original.map(Self.edited)
        #expect(rewritten.map(\.data) != original.map(\.data), "the edits matched no line")
        let context = ChatProjectionContext(windowStart: 0, activity: .working)
        var reducer = AgyTranscriptReducer()
        reducer.append(original)
        let before = reducer.transcript(context)
        reducer.append(rewritten)
        let after = reducer.transcript(context)
        #expect(after == Self.projected(rewritten), "a rewritten step kept the row it had")
        #expect(before != after, "the rewrite changed no row, so it tested nothing")
    }

    @Test func copiesOfAReducerThatAppendDifferentStepsAtTheSameOffsetsStayApart() {
        let original = Self.conversationLines(steps: 400)
        let base = Array(original[..<300])
        let first = Array(original[300...])
        let second = first.map(Self.edited)
        let context = ChatProjectionContext(windowStart: 0, activity: .working)
        var one = AgyTranscriptReducer()
        one.append(base)
        _ = one.transcript(context)
        var two = one
        for (index, (a, b)) in zip(first, second).enumerated() {
            one.append([a])
            two.append([b])
            if index % 7 == 0 {
                #expect(two.transcript(context) == Self.projected(base + second[...index]), "second copy at \(index)")
                #expect(one.transcript(context) == Self.projected(base + first[...index]), "first copy at \(index)")
            }
        }
        #expect(one.transcript(context) == Self.projected(original))
        #expect(two.transcript(context) == Self.projected(base + second))
        #expect(one.transcript(context) != two.transcript(context), "the copies ended alike, so it tested nothing")
    }

    @Test func aCopyThatProjectsWhileItsOriginalAppendsNeverTakesTheOriginalsFold() {
        let original = Self.conversationLines(steps: 400)
        let context = ChatProjectionContext(windowStart: 0, activity: .working)
        var grown = AgyTranscriptReducer()
        grown.append(Array(original[..<300]))
        _ = grown.transcript(context)
        let snapshot = grown
        grown.append(Array(original[300...]))
        _ = grown.transcript(context)
        #expect(snapshot.transcript(context) == Self.projected(Array(original[..<300])))
        #expect(grown.transcript(context) == Self.projected(original))
    }

    @Test(arguments: AgyIncrementalProjectionTests.fixtures)
    func aCallDroppedBeforeItsCompletionArrivesShowsTheCompletionWhenItsPageIsReadAgain(fixture: String) throws {
        let all = try ChatFixture.lines("agy/\(fixture).jsonl")
        let full = Self.projected(all, activity: .idle)
        let context = ChatProjectionContext(windowStart: 0, activity: .idle)
        for cut in stride(from: 1, to: all.count, by: 2) {
            for read in stride(from: cut, to: all.count, by: 3) {
                var reducer = AgyTranscriptReducer()
                reducer.append(Array(all[..<read]))
                _ = reducer.transcript(context)
                reducer.drop(before: all[cut].offset)
                _ = reducer.transcript(ChatProjectionContext(windowStart: all[cut].offset, activity: .idle))
                reducer.append(Array(all[read...]))
                reducer.prepend(Array(all[..<cut]))
                #expect(reducer.transcript(context) == full, "\(fixture): dropped before \(cut), read to \(read)")
            }
        }
    }

    /// A planner step that shows its command, and a record written just before it with the same step index and
    /// another command, so the pairs of calls and results stay as they were.
    private static func duplicatePair(in lines: [ChatLine]) -> (index: Int, earlier: ChatLine)? {
        for index in lines.indices.dropFirst(160) {
            let changed = edited(lines[index])
            guard changed.data != lines[index].data, lines[index].data.range(of: Data("view_file".utf8)) != nil
            else { continue }
            return (index, ChatLine(offset: lines[index - 1].offset + 1, length: changed.length, data: changed.data))
        }
        return nil
    }

    @Test func aRecordWrittenBeforeALoadedOneWithItsStepIndexTakesOverItsRowLikeAFreshProjection() throws {
        let lines = Self.conversationLines(steps: 300)
        let pair = try #require(Self.duplicatePair(in: lines))
        var reducer = AgyTranscriptReducer()
        reducer.append(lines)
        let context = ChatProjectionContext(windowStart: 0, activity: .working)
        let before = reducer.transcript(context)
        reducer.append([pair.earlier])
        var all = lines
        all.insert(pair.earlier, at: pair.index)
        let fresh = Self.projected(all)
        #expect(reducer.transcript(context) == fresh, "the row kept what the later record said")
        #expect(fresh != before, "the earlier record changed no row, so it tested nothing")
    }

    @Test func droppingTheEarlierRecordOfTwoWithOneStepIndexLetsTheLaterOneShowLikeAFreshProjection() throws {
        let lines = Self.conversationLines(steps: 300)
        let pair = try #require(Self.duplicatePair(in: lines))
        var all = lines
        all.insert(pair.earlier, at: pair.index)
        var reducer = AgyTranscriptReducer()
        reducer.append(all)
        let wins = reducer.transcript(ChatProjectionContext(windowStart: 0, activity: .working))
        reducer.drop(before: lines[pair.index].offset)
        let context = ChatProjectionContext(windowStart: lines[pair.index].offset, activity: .working)
        var never = AgyTranscriptReducer()
        never.append(Array(lines[pair.index...]))
        #expect(reducer.transcript(context) == never.transcript(context))
        #expect(wins != Self.projected(lines), "the earlier record changed no row, so it tested nothing")
    }
}
