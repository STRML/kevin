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
}
