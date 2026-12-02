import Darwin
import Foundation
import Testing

@testable import Heeler

/// The Chat timeline for a long conversation: the rows are rebuilt on every change of the transcript, so what
/// one rebuild costs per entry must not climb as the conversation grows, and the one comparison that runs on
/// the main thread must stay under the step budget at 2,000 entries. Every case prints `TIMING` lines; the
/// checks are ratios, with a small floor against clock noise.
@MainActor
@Suite("Chat timeline cost", .serialized)
struct ChatTimelinePerfTests {
    private static let counts = [100, 500, 1_000, 2_000, 4_000]

    private static func entries(_ count: Int) -> [ChatEntry] {
        (0..<count).map { index in
            let content: ChatEntry.Content
            switch index % 4 {
            case 0:
                content = .user(ChatUserMessage(text: "Question \(index): what changed in this part?"))
            case 1:
                let output = (1...12).map { "line \($0) of output from step \(index)" }.joined(separator: "\n")
                content = .tool(
                    ChatToolActivity(
                        kind: .command, name: "Bash", title: "ls -la src/\(index)", status: .succeeded,
                        preview: ChatToolPreview(text: output, isTruncated: false)))
            default:
                content = .assistant(ChatAssistantMessage(text: SwarmPerfFixture.body(bytes: 3_000, seed: index, citing: nil)))
            }
            return ChatEntry(id: ChatEntryID("e\(index)"), sourceOffset: UInt64(index) * 100, content: content)
        }
    }

    private static func elapsed(_ start: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now - start
        return Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1000
    }

    private static func best(reps: Int = 3, _ work: () async -> Void) async -> Double {
        var best = Double.infinity
        for _ in 0..<reps {
            let start = ContinuousClock.now
            await work()
            best = min(best, elapsed(start))
        }
        return best
    }

    private static func perEntryGrowth(_ costs: [Int: Double], from low: Int, to high: Int) -> (low: Double, high: Double) {
        ((costs[low] ?? 0) / Double(low), (costs[high] ?? 0) / Double(high))
    }

    @Test func rebuildingRowsForAnUnchangedConversationCostsTheSamePerEntryAtEveryLength() async {
        var costs: [Int: Double] = [:]
        for count in Self.counts {
            let builder = ChatRowBuilder()
            _ = await builder.rows(for: ChatTimelineInput(entries: Self.entries(count), entriesRevision: 1))
            var revision = 1
            let copy = Self.entries(count)
            costs[count] = await Self.best {
                revision += 1
                _ = await builder.rows(for: ChatTimelineInput(entries: copy, entriesRevision: revision))
            }
            print("TIMING chat.rebuild entries=\(count) ms=\(costs[count] ?? 0)")
        }
        let growth = Self.perEntryGrowth(costs, from: 500, to: 4_000)
        #expect(growth.high <= growth.low * 1.6 + 0.002, "per entry: \(growth.high) ms at 4,000 against \(growth.low) ms at 500")
    }

    @Test func aNewEntryCostsAboutOneRebuildAtEveryLength() async {
        var costs: [Int: Double] = [:]
        for count in Self.counts {
            let builder = ChatRowBuilder()
            let all = Self.entries(count + 1)
            let head = Array(all.prefix(count))
            _ = await builder.rows(for: ChatTimelineInput(entries: head, entriesRevision: 1))
            var steady = Double.infinity
            for revision in 2...4 {
                let start = ContinuousClock.now
                _ = await builder.rows(for: ChatTimelineInput(entries: head, entriesRevision: revision))
                steady = min(steady, Self.elapsed(start))
            }
            let start = ContinuousClock.now
            _ = await builder.rows(for: ChatTimelineInput(entries: all, entriesRevision: 5))
            costs[count] = Self.elapsed(start)
            print("TIMING chat.append entries=\(count) steadyMs=\(steady) appendMs=\(costs[count] ?? 0)")
            #expect((costs[count] ?? 0) <= steady * 3 + 5, "an append at \(count) entries cost \(costs[count] ?? 0) ms against \(steady) ms")
        }
    }

    @Test func fiftyEditsToTheLastAnswerCostAboutOneRebuildEachAtEveryLength() async {
        for count in [500, 2_000, 4_000] {
            var all = Self.entries(count)
            let builder = ChatRowBuilder()
            _ = await builder.rows(for: ChatTimelineInput(entries: all, entriesRevision: 1))
            var steady = Double.infinity
            for revision in 2...4 {
                let start = ContinuousClock.now
                _ = await builder.rows(for: ChatTimelineInput(entries: all, entriesRevision: revision))
                steady = min(steady, Self.elapsed(start))
            }
            var worst = 0.0
            var total = 0.0
            let last = all.count - 1
            var rng = SwarmPerfFixture.Generator(state: 11)
            var text = SwarmPerfFixture.body(bytes: 3_000, seed: 90_001, citing: nil)
            for edit in 0..<50 {
                text += SwarmPerfFixture.paragraph(&rng, words: 60) + "\n\n"
                all[last] = ChatEntry(
                    id: all[last].id, sourceOffset: all[last].sourceOffset,
                    content: .assistant(ChatAssistantMessage(text: text)))
                let start = ContinuousClock.now
                _ = await builder.rows(for: ChatTimelineInput(entries: all, entriesRevision: 5 + edit))
                let milliseconds = Self.elapsed(start)
                worst = max(worst, milliseconds)
                total += milliseconds
            }
            print("TIMING chat.streamEdits entries=\(count) steadyMs=\(steady) worstEditMs=\(worst) meanEditMs=\(total / 50)")
            #expect(worst <= steady * 4 + 25, "an edit at \(count) entries cost \(worst) ms against \(steady) ms for an unchanged rebuild")
        }
    }

    @Test func coldBuildingTheRowsCostsTheSamePerEntryAtEveryLength() async {
        var costs: [Int: Double] = [:]
        for count in Self.counts {
            let entries = Self.entries(count)
            let builder = ChatRowBuilder()
            let start = ContinuousClock.now
            _ = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 1))
            costs[count] = Self.elapsed(start)
            print("TIMING chat.cold entries=\(count) ms=\(costs[count] ?? 0)")
        }
        let growth = Self.perEntryGrowth(costs, from: 500, to: 4_000)
        #expect(growth.high <= growth.low * 2 + 0.01, "per entry: \(growth.high) ms at 4,000 against \(growth.low) ms at 500")
    }

    #if DEBUG && targetEnvironment(simulator)
    private static func relievedFootprintMB() -> Double? {
        malloc_zone_pressure_relief(nil, 0)
        guard let sample = try? ProcessMemorySample.current() else { return nil }
        return Double(sample.footprintBytes) / 1_048_576
    }

    /// What a conversation holds in memory once its rows are built: a phone that is killed is a phone that held too much.
    @Test func theRowsOfALongConversationHoldTheSameBytesPerEntryAtEveryLength() async throws {
        var perEntry: [Int: Double] = [:]
        // Process-wide: other suites in the same process move this delta, so read it from a focused run or repeats.
        for count in [500, 2_000, 4_000] {
            let before = try #require(Self.relievedFootprintMB(), "the process footprint could not be read")
            let entries = Self.entries(count)
            let afterEntries = try #require(Self.relievedFootprintMB())
            let builder = ChatRowBuilder()
            let rows = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 1))
            let afterRows = try #require(Self.relievedFootprintMB())
            perEntry[count] = (afterRows - afterEntries) * 1_048_576 / Double(count)
            print(
                "GROWTH chat.memory entries=\(count) entriesMB=\(afterEntries - before) rowsMB=\(afterRows - afterEntries) "
                    + "bytesPerEntry=\(perEntry[count] ?? 0) rows=\(rows.count)")
            withExtendedLifetime((entries, builder, rows)) {}
        }
        let low = try #require(perEntry[500])
        let high = try #require(perEntry[4_000])
        #expect(high <= low * 2 + 4_096, "bytes per entry: \(high) at 4,000 against \(low) at 500")
    }
    #endif

    @Test func comparingTwoMaterialisationsOfALongConversationFitsTheMainThreadStep() {
        for count in Self.counts {
            let left = ChatTimelineInput(entries: Self.entries(count), entriesRevision: 1)
            let right = ChatTimelineInput(entries: Self.entries(count), entriesRevision: 2)
            let start = ContinuousClock.now
            let equal = left == right
            let milliseconds = Self.elapsed(start)
            print("TIMING chat.compare entries=\(count) equal=\(equal) ms=\(milliseconds)")
            if count == 2_000 { #expect(milliseconds < 250) }
        }
    }
}
