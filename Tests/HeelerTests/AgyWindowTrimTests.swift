#if DEBUG
import Foundation
import Testing

@testable import Heeler

/// Chat holds the steps it read, and a long conversation read back through older pages holds all of them. While the
/// timeline follows the tail nobody sees the top of that window, so the engine lets go of it and reads it again when
/// the reader scrolls there.
@MainActor
@Suite("Antigravity window trim", .serialized)
struct AgyWindowTrimTests {
    private static let id = "00000000-0000-4000-8000-0000000000bb"
    private static let path = "/home/dev/.gemini/antigravity-cli/brain/\(id)/.system_generated/logs/transcript_full.jsonl"

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }

    // MARK: Reducer

    @Test(arguments: AgyIncrementalProjectionTests.fixtures)
    func aReducerThatDroppedTheStepsBeforeAnOffsetEqualsOneThatNeverHeldThem(fixture: String) throws {
        let all = try ChatFixture.lines("agy/\(fixture).jsonl")
        for cut in stride(from: 1, to: all.count, by: 2) {
            var dropped = AgyTranscriptReducer()
            dropped.append(all)
            _ = dropped.transcript(ChatProjectionContext(windowStart: 0, activity: .working))
            dropped.drop(before: all[cut].offset)
            var never = AgyTranscriptReducer()
            never.append(Array(all[cut...]))
            for activity in [ChatAgentActivity.working, .idle] {
                let context = ChatProjectionContext(windowStart: all[cut].offset, activity: activity)
                #expect(dropped.transcript(context) == never.transcript(context), "\(fixture) dropped before line \(cut), \(activity)")
            }
        }
    }

    @Test func aReducerOverItsCapNamesTheOffsetThatKeepsTheNewestStepsUnderIt() throws {
        var conversation = AgySyntheticTranscript()
        var framer = JSONLLineFramer(startOffset: 0)
        var reducer = AgyTranscriptReducer()
        let lines = framer.append(conversation.conversation(steps: 3_000))
        reducer.append(lines)
        #expect(reducer.trimOffset(maxCount: 3_000, maxBytes: .max) == nil, "a window at its cap named an offset")
        let cut = try #require(reducer.trimOffset(maxCount: 1_000, maxBytes: .max))
        let kept = lines.filter { $0.offset >= cut }
        #expect(kept.count <= 1_000 && kept.count >= 990, "keeping from \(cut) holds \(kept.count) steps")
        let bytes = try #require(reducer.trimOffset(maxCount: .max, maxBytes: 2 << 20))
        let keptBytes = lines.filter { $0.offset >= bytes }.dropLast().reduce(0) { $0 + $1.length }
        #expect(keptBytes <= 2 << 20, "keeping from \(bytes) holds \(keptBytes) bytes")
    }

    private static func runningWork(_ transcript: ChatTranscript) -> [String] {
        transcript.backgroundWork.filter { $0.state == .running }.map(\.id).sorted()
    }

    @Test(arguments: AgyIncrementalProjectionTests.fixtures)
    func workLaunchedBeforeACutAndEndingAfterItIsStillRunningAndEndsWhenItsPageIsReadAgain(fixture: String) throws {
        let all = try ChatFixture.lines("agy/\(fixture).jsonl")
        let idle = ChatProjectionContext(windowStart: 0, activity: .idle)
        let fullEnd = AgyIncrementalProjectionTests.projected(all, activity: .idle)
        for read in stride(from: 2, to: all.count, by: 2) {
            var reducer = AgyTranscriptReducer()
            reducer.append(Array(all[..<read]))
            let whole = reducer.transcript(idle)
            guard let cut = reducer.trimOffset(maxCount: max(2, read / 2), maxBytes: .max) else { continue }
            reducer.drop(before: cut)
            let trimmed = reducer.transcript(ChatProjectionContext(windowStart: cut, activity: .idle))
            #expect(
                Self.runningWork(trimmed) == Self.runningWork(whole),
                "\(fixture): work running after \(read) lines changed when the window was cut at \(cut)")
            reducer.append(Array(all[read...]))
            let ended = reducer.transcript(ChatProjectionContext(windowStart: cut, activity: .idle))
            #expect(
                Self.runningWork(ended) == Self.runningWork(fullEnd),
                "\(fixture): work running at the end differs after a cut at \(cut) with \(read) lines read")
            reducer.prepend(Array(all[..<all.firstIndex { $0.offset >= cut }!]))
            #expect(reducer.transcript(idle) == fullEnd, "\(fixture): cut at \(cut), read to \(read)")
        }
    }

    @Test(arguments: AgyIncrementalProjectionTests.fixtures)
    func workThatIsStillRunningHoldsBackNoMoreThanTwiceTheCap(fixture: String) throws {
        let all = try ChatFixture.lines("agy/\(fixture).jsonl")
        for read in stride(from: 2, to: all.count, by: 2) {
            var reducer = AgyTranscriptReducer()
            reducer.append(Array(all[..<read]))
            _ = reducer.transcript(ChatProjectionContext(windowStart: 0, activity: .idle))
            guard let cut = reducer.trimOffset(maxCount: 3, maxBytes: .max) else { continue }
            #expect(all[..<read].filter { $0.offset >= cut }.count <= 6, "\(fixture): \(read) lines read, cut at \(cut)")
        }
    }

    /// Feeds `lines` to an engine that follows the tail with a window of `cap` steps, `linesPerPoll` lines to a poll, and
    /// compares the work running after every poll with a reducer that never trims.
    private static func followAndCompareRunningWork(
        _ lines: [ChatLine], data: Data, label: String, cap: Int, linesPerPoll: Int
    ) async -> (trimmed: Bool, last: ChatConversationSnapshot?) {
        func chunk(_ index: Int) -> Data {
            let end = index + 1 < lines.count ? Int(lines[index + 1].offset) : data.count
            return data.subdata(in: Int(lines[index].offset)..<end)
        }
        let files = VirtualHostFiles()
        await files.write(chunk(0) + chunk(1), at: path)
        let engine = Self.engine(files)
        await engine.setWindowLimit(count: cap, bytes: .max)
        let following = ChatProjectionContext(activity: .idle, followsTail: true)
        var last = await engine.open(directories: ["/home/dev/proj"], context: following)
        var trimmed = false
        for first in stride(from: 2, to: lines.count, by: linesPerPoll) {
            let end = min(first + linesPerPoll, lines.count) - 1
            for index in first...end { await files.append(chunk(index), to: path) }
            last = await engine.poll(context: following)
            trimmed = trimmed || (last.windowStart ?? 0) > 0
            let want = runningWork(AgyIncrementalProjectionTests.projected(Array(lines[...end]), activity: .idle))
            #expect(
                runningWork(last.transcript) == want,
                "\(label), cap \(cap), \(linesPerPoll) lines a poll: work running after \(end + 1) lines")
        }
        return (trimmed, last)
    }

    fileprivate struct Pace: Sendable {
        let cap: Int
        let linesPerPoll: Int

        static let all = [1, 2, 4].flatMap { cap in [1, 3].map { Pace(cap: cap, linesPerPoll: $0) } }
    }

    @Test(arguments: AgyIncrementalProjectionTests.fixtures, Pace.all)
    fileprivate func workRunningAtEveryPollMatchesAnUntrimmedReducerWhileTheEngineTrimsInThePoll(
        fixture: String, pace: Pace
    ) async throws {
        let (cap, linesPerPoll) = (pace.cap, pace.linesPerPoll)
        let data = try ChatFixture.data("agy/\(fixture).jsonl")
        let lines = JSONLLineFramer.lines(in: data)
        let result = await Self.followAndCompareRunningWork(
            lines, data: data, label: fixture, cap: cap, linesPerPoll: linesPerPoll)
        #expect(result.trimmed || lines.count < 8, "\(fixture): the window was never trimmed, so it tested nothing")
    }

    // MARK: Subagents launched above the cut

    nonisolated private static let subagentID = "11111111-1111-4000-8000-000000000001"

    nonisolated private static func dated(_ step: JSONValue, at index: Int) -> JSONValue {
        guard case .object(var fields) = step else { return step }
        fields["created_at"] = .string(
            "2026-11-07T\(String(format: "%02d:%02d:%02d", 8 + index / 3_600, index / 60 % 60, index % 60))Z")
        return .object(fields)
    }

    private struct StepList {
        var steps: [JSONValue] = []

        mutating func add(
            _ source: String, _ type: String, status: String = "DONE", content: String? = nil,
            calls: KeyValuePairs<String, JSONValue> = [:]
        ) {
            steps.append(
                AgyWindowTrimTests.dated(
                    AgyToolActivityTests.step(steps.count, source, type, status: status, content: content, calls: calls),
                    at: steps.count))
        }

        /// A cron that ends after `iterations` fires; returns its task id.
        mutating func launchCron(iterations: Int) -> String {
            let conversation = AgyWindowTrimTests.subagentID
            add(
                "MODEL", "PLANNER_RESPONSE",
                calls: [
                    "schedule": .object([
                        "CronExpression": .string("*/5 * * * *"), "Prompt": .string("tick"),
                        "MaxIterations": .number(Double(iterations)),
                    ])
                ])
            let task = steps.count
            add(
                "MODEL", "GENERIC", status: "RUNNING",
                content: AgyToolActivityTests.background(conversation, task: task, "Cron: */5 * * * *, Prompt: tick"))
            return "\(conversation)/task-\(task)"
        }

        /// A command or timer sent to the background; returns its task id.
        mutating func launchBackground(_ kind: String) -> String {
            let conversation = AgyWindowTrimTests.subagentID
            let call: JSONValue =
                kind == "timer"
                ? .object(["DurationSeconds": .number(600), "Prompt": .string("check")])
                : .object(["CommandLine": .string("sleep 600")])
            add("MODEL", "PLANNER_RESPONSE", calls: [kind == "timer" ? "schedule" : "run_command": call])
            let task = steps.count
            add(
                "MODEL", "GENERIC", status: "RUNNING",
                content: AgyToolActivityTests.background(
                    conversation, task: task, kind == "timer" ? "Timer: 10m, Prompt: check" : "sleep 600"))
            return "\(conversation)/task-\(task)"
        }

        mutating func launchSubagent(_ id: String) {
            add("MODEL", "PLANNER_RESPONSE", calls: ["invoke_subagent": .object(["TypeName": .string("research"), "Role": .string("Reader")])])
            add("MODEL", "GENERIC", content: AgyTranscriptReducerTests.launchedSubagentResult(id))
        }

        mutating func message(from sender: String, _ content: String) {
            add(
                "SYSTEM_SDK", "SYSTEM_MESSAGE",
                content: AgyTranscriptReducerTests.systemMessage(timestamp: "2026-11-07T16:24:30Z", sender: sender, content: content))
        }

        mutating func filler(_ count: Int) {
            for _ in 0..<count { add("MODEL", "PLANNER_RESPONSE", content: "Working on it.") }
        }

        var jsonl: (data: Data, lines: [ChatLine]) {
            let data = Data(AgyToolActivityTests.jsonl(steps).utf8)
            return (data, JSONLLineFramer.lines(in: data))
        }
    }

    @Test(arguments: ["reply", "error", "kill", "killAll", "restart"], [1, 3])
    func aSubagentLaunchedAboveTheCutEndsWhenItsReplyErrorKillOrRestartIsReadAfterIt(ending: String, linesPerPoll: Int)
        async throws
    {
        let id = Self.subagentID
        var list = StepList()
        list.add("USER_EXPLICIT", "USER_INPUT", content: "<USER_REQUEST>\nRead the router\n</USER_REQUEST>")
        list.launchSubagent(id)
        list.filler(10)
        switch ending {
        case "reply": list.message(from: id, "Found 3 callers.")
        case "error":
            list.message(
                from: "system",
                "The subagent Reader (research) with id \"\(id)\" encountered an error and has either stopped or failed to start execution: boom")
        case "kill":
            list.add(
                "MODEL", "PLANNER_RESPONSE",
                calls: ["manage_subagents": .object(["Action": .string("kill"), "ConversationIds": .array([.string(id)])])])
            list.add("MODEL", "GENERIC", content: "Killed 1 subagent.")
        case "killAll":
            list.add("MODEL", "PLANNER_RESPONSE", calls: ["manage_subagents": .object(["Action": .string("kill_all")])])
            list.add("MODEL", "GENERIC", content: "Killed all subagents.")
        default: list.message(from: "system", AgyTranscriptReducer.restartNotice + ".")
        }
        list.filler(10)
        let file = list.jsonl
        let result = await Self.followAndCompareRunningWork(
            file.lines, data: file.data, label: ending, cap: 2, linesPerPoll: linesPerPoll)
        #expect(result.trimmed, "\(ending): the window was never trimmed, so it tested nothing")
        let last = try #require(result.last)
        #expect(Self.runningWork(last.transcript).isEmpty, "\(ending): the subagent still shows as running")
    }

    fileprivate struct BackgroundEnding: Sendable {
        let kind: String
        let ending: String

        static let all = ["command", "timer"].flatMap { kind in
            ["finish", "kill", "fire"].map { BackgroundEnding(kind: kind, ending: $0) }
        }
    }

    @Test(arguments: BackgroundEnding.all, [1, 3])
    fileprivate func aCommandOrTimerLaunchedAboveTheCutEndsWhenItsFinishKillOrFireIsReadAfterIt(
        background: BackgroundEnding, linesPerPoll: Int
    ) async throws {
        let (kind, ending) = (background.kind, background.ending)
        var list = StepList()
        list.add("USER_EXPLICIT", "USER_INPUT", content: "<USER_REQUEST>\nWatch the build\n</USER_REQUEST>")
        let task = list.launchBackground(kind)
        list.filler(10)
        switch ending {
        case "finish":
            list.message(from: "system", "Task id \"\(task)\" finished with result:\nCommand exited with code 0.")
        case "kill":
            list.add(
                "MODEL", "PLANNER_RESPONSE",
                calls: ["manage_task": .object(["Action": .string("kill"), "TaskId": .string(task)])])
            list.add("MODEL", "GENERIC", content: "Killed task.")
        default: list.message(from: task, "check")
        }
        list.filler(10)
        let file = list.jsonl
        let result = await Self.followAndCompareRunningWork(
            file.lines, data: file.data, label: "\(kind) \(ending)", cap: 2, linesPerPoll: linesPerPoll)
        #expect(result.trimmed, "\(kind) \(ending): the window was never trimmed, so it tested nothing")
        let last = try #require(result.last)
        let ends = !(kind == "command" && ending == "fire")
        #expect(Self.runningWork(last.transcript).isEmpty == ends, "\(kind) \(ending): running work at the end")
    }

    @Test(arguments: [1, 2, 3], [1, 3])
    func aCronLaunchedAboveTheCutStopsAtItsLastIterationWhetherOrNotEarlierFiresAreStillLoaded(
        cap: Int, linesPerPoll: Int
    ) async throws {
        var list = StepList()
        list.add("USER_EXPLICIT", "USER_INPUT", content: "<USER_REQUEST>\nTick twice\n</USER_REQUEST>")
        let task = list.launchCron(iterations: 2)
        list.filler(3)
        list.message(from: task, "tick")
        list.filler(3)
        list.message(from: task, "tick")
        list.filler(3)
        let file = list.jsonl
        let result = await Self.followAndCompareRunningWork(
            file.lines, data: file.data, label: "cron", cap: cap, linesPerPoll: linesPerPoll)
        #expect(result.trimmed, "cron cap \(cap): the window was never trimmed, so it tested nothing")
        let last = try #require(result.last)
        #expect(Self.runningWork(last.transcript).isEmpty, "cron cap \(cap): still running after its last fire")
    }

    @Test func aCronsFirstFireReadAgainFromAnOlderPageIsCountedOnceAndTheSecondDistinctFireEndsIt() throws {
        var list = StepList()
        list.add("USER_EXPLICIT", "USER_INPUT", content: "<USER_REQUEST>\nTick twice\n</USER_REQUEST>")
        let task = list.launchCron(iterations: 2)
        list.filler(3)
        list.message(from: task, "tick")
        list.filler(3)
        list.message(from: task, "tick")
        list.filler(3)
        let lines = list.jsonl.lines
        func context(_ first: Int) -> ChatProjectionContext {
            ChatProjectionContext(windowStart: lines[first].offset, activity: .idle)
        }
        var reducer = AgyTranscriptReducer()
        reducer.append(Array(lines[..<10]))
        _ = reducer.transcript(ChatProjectionContext(windowStart: 0, activity: .idle))
        reducer.drop(before: lines[8].offset)
        let work = "agy:task:\(task)"
        func ended(_ first: Int) -> Bool {
            reducer.transcript(context(first)).backgroundWorkEnds[work] != nil
        }
        #expect(!ended(8), "the cron ended on the first cut")
        reducer.prepend(Array(lines[4..<8]))
        #expect(!ended(4), "the first fire read again from an older page ended the cron")
        reducer.append(Array(lines[10...]))
        #expect(ended(4), "the second distinct fire did not end the cron")
    }

    @Test func manyLaunchCutAndFinishCyclesLeaveABoundedWorkListThatKeepsWhatStillRuns() async throws {
        var list = StepList()
        list.add("USER_EXPLICIT", "USER_INPUT", content: "<USER_REQUEST>\nRead everything\n</USER_REQUEST>")
        var neverReplied = 0
        for cycle in 0..<150 {
            let id = String(format: "%08d-1111-4000-8000-000000000001", cycle)
            list.launchSubagent(id)
            list.filler(1)
            if cycle % 10 == 0 {
                neverReplied += 1
            } else {
                list.message(from: id, "Done.")
            }
        }
        let file = list.jsonl
        let result = await Self.followAndCompareRunningWork(
            file.lines, data: file.data, label: "cycles", cap: 4, linesPerPoll: 7)
        let last = try #require(result.last)
        #expect(Self.runningWork(last.transcript).count == neverReplied)
        #expect(last.transcript.backgroundWork.count <= neverReplied + 40, "\(last.transcript.backgroundWork.count) items held")
    }

    @Test func aNewestRecordOverTheByteCapIsKeptWhileItsPredecessorsAreEvicted() throws {
        var conversation = AgySyntheticTranscript()
        var data = conversation.conversation(steps: 3_000)
        let padded = String(decoding: conversation.result().utf8, as: UTF8.self)
            .replacingOccurrences(of: "Created At:", with: String(repeating: "a", count: 6 << 20) + " Created At:")
        data.append(Data(padded.utf8))
        var framer = JSONLLineFramer(startOffset: 0, lineCap: 8 << 20)
        let lines = framer.append(data)
        let newest = try #require(lines.last)
        #expect(newest.length > 5 << 20, "the newest record is \(newest.length) bytes")
        var reducer = AgyTranscriptReducer()
        reducer.append(lines)
        let cut = try #require(reducer.trimOffset(maxCount: .max, maxBytes: 5 << 20), "an oversized newest record held back every eviction")
        let kept = lines.filter { $0.offset >= cut }
        #expect(kept.last == newest)
        #expect(kept.count > 1, "the newest record evicted its predecessors too")
        #expect(kept.dropLast().reduce(0) { $0 + $1.length } <= 5 << 20)
        #expect(
            lines.dropLast().reduce(0) { $0 + $1.length } > 5 << 20, "the predecessors fit under the cap, so nothing was evicted")
        #expect(kept.count < lines.count, "no record was evicted")
    }

    // MARK: Engine

    private static func engine(_ files: VirtualHostFiles) -> ChatConversationEngine {
        ChatConversationEngine(
            reference: ConversationReference(program: .agy, sessionID: id),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .agy, conversationID: id),
            files: files.hostFiles(), cache: VolatileChatTranscriptCache(), adapter: .agy)
    }

    private static func fill(_ engine: ChatConversationEngine, to count: Int, context: ChatProjectionContext) async
        -> ChatConversationSnapshot
    {
        var snapshot = await engine.open(directories: ["/home/dev/proj"], context: context)
        var requests = 0
        while snapshot.transcript.entries.count < count, snapshot.older != .reachedStart, requests < 400 {
            snapshot = await engine.loadOlder(context: context, automatic: false)
            requests += 1
        }
        return snapshot
    }

    private static func tailIDs(_ snapshot: ChatConversationSnapshot) -> [ChatEntry] {
        Array(snapshot.transcript.entries.suffix(200))
    }

    @Test func aWindowFilledByOlderPagesStaysUntilTheTimelineFollowsTheTail() async throws {
        var conversation = AgySyntheticTranscript()
        let files = VirtualHostFiles()
        await files.write(conversation.conversation(steps: 8_000), at: Self.path)
        let engine = Self.engine(files)
        await engine.setBrowseEviction(false)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        var snapshot = await Self.fill(engine, to: 4_000, context: reading)
        let held = snapshot.transcript.entries.count
        #expect(held >= 4_000)
        for chunk in conversation.tail(steps: 20) {
            await files.append(chunk, to: Self.path)
            snapshot = await engine.poll(context: reading)
        }
        #expect(snapshot.transcript.entries.count >= held, "a window the reader scrolled in lost entries")
    }

    @Test func aFollowedWindowOverItsCapLetsGoOfItsTopAndReadsItAgainOnRequest() async throws {
        var conversation = AgySyntheticTranscript()
        let files = VirtualHostFiles()
        await files.write(conversation.conversation(steps: 8_000), at: Self.path)
        let trimming = Self.engine(files)
        let keeping = Self.engine(files)
        await trimming.setBrowseEviction(false)
        await trimming.setWindowLimit(count: 2_000, bytes: 4 << 20)
        await keeping.setBrowseEviction(false)
        await keeping.setWindowLimit(count: 2_000, bytes: 4 << 20)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        let following = ChatProjectionContext(activity: .idle, followsTail: true)
        var trimmed = await Self.fill(trimming, to: 4_000, context: reading)
        var kept = await Self.fill(keeping, to: 4_000, context: reading)
        let heldBefore = trimmed.transcript.entries.count
        let startBefore = try #require(trimmed.windowStart)

        for chunk in conversation.tail(steps: 50) {
            await files.append(chunk, to: Self.path)
            trimmed = await trimming.poll(context: following)
            kept = await keeping.poll(context: reading)
        }

        let startAfter = try #require(trimmed.windowStart)
        print("TIMING agy.trim heldBefore=\(heldBefore) heldAfter=\(trimmed.transcript.entries.count)")
        #expect(startAfter > startBefore, "the window still starts at \(startAfter)")
        #expect(trimmed.transcript.entries.count <= 3_000, "\(trimmed.transcript.entries.count) entries held while following")
        #expect(trimmed.transcript.entries.count >= 1_500, "the trim left only \(trimmed.transcript.entries.count) entries")
        #expect(trimmed.older == .available, "the head was not reached: \(trimmed.older)")
        #expect(Self.tailIDs(trimmed) == Self.tailIDs(kept), "the newest entries differ from a window that kept everything")

        let mark = await files.reads.count
        let back = await trimming.loadOlder(context: reading, automatic: false)
        #expect(back.transcript.entries.count > trimmed.transcript.entries.count, "older history was not read again")
        #expect(back.windowStart ?? .max < startAfter)
        let read = await files.reads.dropFirst(mark).reduce(0) { $0 + $1.maxBytes }
        #expect(read <= 12 << 20, "one older page requested \(read) bytes")
        #expect(Self.tailIDs(back) == Self.tailIDs(kept))
    }

    @Test func eachAppendCostsTheSameWhateverTheWindowThatWasRequested() async throws {
        var conversation = AgySyntheticTranscript()
        let files = VirtualHostFiles()
        await files.write(conversation.conversation(steps: 24_000), at: Self.path)
        let engine = Self.engine(files)
        await engine.setBrowseEviction(false)
        await engine.setWindowLimit(count: 2_000, bytes: 4 << 20)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        let following = ChatProjectionContext(activity: .idle, followsTail: true)
        var snapshot = await engine.open(directories: ["/home/dev/proj"], context: reading)
        var means: [(requested: Int, held: Int, mean: Double)] = []
        for requested in [500, 2_000, 10_000] {
            var requests = 0
            while snapshot.transcript.entries.count < requested, snapshot.older != .reachedStart, requests < 400 {
                snapshot = await engine.loadOlder(context: reading, automatic: false)
                requests += 1
            }
            var total = 0.0
            var held = 0
            for chunk in conversation.tail(steps: 50) {
                await files.append(chunk, to: Self.path)
                let start = ContinuousClock.now
                snapshot = await engine.poll(context: following)
                total += Self.milliseconds(since: start)
                held = max(held, snapshot.transcript.entries.count)
            }
            print("TIMING agy.trim.cost requested=\(requested) heldMax=\(held) appendMeanMs=\(total / 50)")
            means.append((requested, held, total / 50))
        }
        let first = try #require(means.first)
        let last = try #require(means.last)
        #expect(last.held <= 4_000, "\(last.held) entries held after asking for \(last.requested)")
        #expect(last.mean <= first.mean * 2 + 15, "an append cost \(last.mean) ms after \(last.requested) against \(first.mean) ms")
    }
}
#endif
