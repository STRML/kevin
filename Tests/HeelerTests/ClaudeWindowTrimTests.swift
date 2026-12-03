#if DEBUG
import Foundation
import Testing

@testable import Heeler

/// A Claude Code session read while the timeline follows its tail holds the records it read, and a long one holds
/// them all. Nobody sees the top of that window, so the engine lets go of it and reads it again when the reader
/// scrolls there, as it does for Antigravity.
@MainActor
@Suite("Claude window trim", .serialized)
struct ClaudeWindowTrimTests {
    private static let session = "00000000-0000-4000-8000-0000000000cc"
    private static let hostID = UUID()
    private static let path = "/home/dev/.claude/projects/-home-dev-proj/\(session).jsonl"

    /// Turns of five records each: a prompt, a Bash call, its result, a reply and the turn's end.
    private struct Conversation {
        private var count = 0
        private var leaf: String?

        private func parent() -> String { leaf.map { "\"\($0)\"" } ?? "null" }

        mutating func turn(resultBytes: Int = 1_500) -> String {
            let opening = begin()
            return opening + finish(resultBytes: resultBytes)
        }

        /// The prompt and the call of the next turn, with no result yet.
        mutating func begin() -> String {
            count += 1
            let n = count
            let lines = [
                #"{"type":"user","uuid":"p\#(n)","parentUuid":\#(parent()),"message":{"role":"user","content":"Run step \#(n)"},"promptSource":"typed","origin":{"kind":"human"}}"#,
                #"{"type":"assistant","uuid":"a\#(n)","parentUuid":"p\#(n)","message":{"id":"m\#(n)a","role":"assistant","content":[{"type":"tool_use","id":"toolu_\#(n)","name":"Bash","input":{"command":"make step\#(n)","description":"Run step \#(n)"}}]},"apiBlockIndex":0}"#,
            ]
            leaf = "a\(n)"
            return lines.joined(separator: "\n") + "\n"
        }

        /// The result, the reply and the end of the turn `begin` opened.
        mutating func finish(resultBytes: Int = 1_500) -> String {
            let n = count
            let output = String(repeating: "output ", count: resultBytes / 7)
            let lines = [
                #"{"type":"user","uuid":"r\#(n)","parentUuid":"a\#(n)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_\#(n)","content":"\#(output)"}]},"toolUseResult":{"stdout":"\#(output)","stderr":"","interrupted":false}}"#,
                #"{"type":"assistant","uuid":"b\#(n)","parentUuid":"r\#(n)","message":{"id":"m\#(n)b","role":"assistant","content":[{"type":"text","text":"Step \#(n) is done."}]},"apiBlockIndex":0}"#,
                #"{"type":"system","subtype":"turn_duration","uuid":"t\#(n)","parentUuid":"b\#(n)","durationMs":900}"#,
            ]
            leaf = "t\(n)"
            return lines.joined(separator: "\n") + "\n"
        }

        mutating func data(turns: Int) -> Data {
            Data((0..<turns).map { _ in turn() }.joined().utf8)
        }
    }

    private static func lines(_ data: Data) -> [ChatLine] {
        JSONLLineFramer.lines(in: data, lineCap: 8 << 20, prefixCap: 16 << 10)
    }

    // MARK: Reducer

    @Test func aReducerThatDroppedTheRecordsBeforeAnOffsetProjectsWhatOneThatNeverHeldThemDoes() {
        var conversation = Conversation()
        let all = Self.lines(conversation.data(turns: 30))
        for cut in stride(from: 1, to: all.count, by: 2) {
            var dropped = ClaudeSample.reducer(all)
            dropped.drop(before: all[cut].offset)
            let never = ClaudeSample.reducer(Array(all[cut...]))
            for activity in [ChatAgentActivity.working, .idle] {
                let context = ChatProjectionContext(windowStart: all[cut].offset, activity: activity)
                let kept = dropped.transcript(context)
                let fresh = never.transcript(context)
                #expect(kept.entries == fresh.entries, "dropped before record \(cut), \(activity)")
                #expect(kept.turns == fresh.turns, "dropped before record \(cut), \(activity): turns")
            }
        }
    }

    @Test func aReducerOverItsCapNamesTheOffsetThatKeepsTheNewestRecordsUnderIt() throws {
        var conversation = Conversation()
        let all = Self.lines(conversation.data(turns: 400))
        let reducer = ClaudeSample.reducer(all)
        #expect(reducer.trimOffset(maxCount: all.count, maxBytes: .max) == nil, "a window at its cap named an offset")
        let cut = try #require(reducer.trimOffset(maxCount: 1_000, maxBytes: .max))
        let kept = all.filter { $0.offset >= cut }
        #expect(kept.count <= 1_000 && kept.count >= 990, "keeping from \(cut) holds \(kept.count) records")
        let byBytes = try #require(reducer.trimOffset(maxCount: .max, maxBytes: 200 << 10))
        let keptBytes = all.filter { $0.offset >= byBytes }.dropLast().reduce(0) { $0 + $1.length }
        #expect(keptBytes <= 200 << 10, "keeping from \(byBytes) holds \(keptBytes) bytes")
    }

    @Test func aRecordLongerThanTheByteCapIsLetGoWithTheOnesBeforeItAndTheNewestReplyStays() throws {
        var conversation = Conversation()
        var data = conversation.data(turns: 20)
        data.append(Data(conversation.turn(resultBytes: 600_000).utf8))
        let all = Self.lines(data)
        let reducer = ClaudeSample.reducer(all)
        let cut = try #require(reducer.trimOffset(maxCount: .max, maxBytes: 64 << 10))
        #expect(cut > 0 && cut <= all[all.count - 1].offset, "the cut \(cut) lost the newest record")
        var dropped = reducer
        dropped.drop(before: cut)
        let transcript = dropped.transcript(ChatProjectionContext(windowStart: cut, activity: .idle))
        #expect(transcript.entries.last.map { $0.id.rawValue } == "text:b21", "the newest reply is not the last entry")
    }

    @Test func aReducerThatDroppedTheRecordsFromAnOffsetProjectsWhatOneThatNeverReadThemDoes() {
        var conversation = Conversation()
        let all = Self.lines(conversation.data(turns: 30))
        for cut in stride(from: 1, to: all.count, by: 2) {
            var evicted = ClaudeSample.reducer(all)
            evicted.drop(from: all[cut].offset)
            let never = ClaudeSample.reducer(Array(all[..<cut]))
            for activity in [ChatAgentActivity.working, .idle] {
                let context = ChatProjectionContext(windowStart: 0, activity: activity)
                let kept = evicted.transcript(context)
                let fresh = never.transcript(context)
                #expect(kept.entries == fresh.entries, "dropped from record \(cut), \(activity)")
                #expect(kept.turns == fresh.turns, "dropped from record \(cut), \(activity): turns")
            }
        }
    }

    @Test func aReducerOverItsCapNamesTheOffsetThatKeepsTheOldestRecordsUnderIt() throws {
        var conversation = Conversation()
        let all = Self.lines(conversation.data(turns: 60))
        let reducer = ClaudeSample.reducer(all)
        #expect(reducer.evictOffset(maxCount: all.count, maxBytes: .max) == nil, "a window at its cap named an offset")
        let cut = try #require(reducer.evictOffset(maxCount: 100, maxBytes: .max))
        #expect(all.filter { $0.offset < cut }.count == 100)
        let byBytes = try #require(reducer.evictOffset(maxCount: .max, maxBytes: 50 << 10))
        let kept = all.filter { $0.offset < byBytes }.dropFirst().reduce(0) { $0 + $1.length }
        #expect(kept <= 50 << 10, "keeping before \(byBytes) holds \(kept) bytes")
    }

    private static let enqueue = #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-10-16T15:39:24.530Z","content":"Also check the README","sessionId":"s1"}"#

    /// A turn that opens, queues a prompt, and runs `calls` more Bash calls before anything delivers it.
    private static func busyTurn(calls: Int) -> String {
        var parent = "p1"
        var lines = [
            #"{"type":"user","uuid":"p1","parentUuid":null,"message":{"role":"user","content":"Run the tests"},"promptSource":"typed","origin":{"kind":"human"}}"#,
            enqueue,
        ]
        for n in 1...calls {
            lines.append(
                #"{"type":"assistant","uuid":"a\#(n)","parentUuid":"\#(parent)","message":{"id":"m\#(n)","role":"assistant","content":[{"type":"tool_use","id":"toolu_\#(n)","name":"Bash","input":{"command":"make step\#(n)","description":"Step \#(n)"}}]},"apiBlockIndex":0}"#)
            lines.append(
                #"{"type":"user","uuid":"r\#(n)","parentUuid":"a\#(n)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_\#(n)","content":"ok"}]},"toolUseResult":{"stdout":"ok","stderr":"","interrupted":false}}"#)
            parent = "r\(n)"
        }
        return lines.joined(separator: "\n")
    }

    private static let delivery = [
        #"{"type":"queue-operation","operation":"remove","timestamp":"2026-10-16T15:39:53.049Z","content":"Also check the README","sessionId":"s1"}"#,
        #"{"type":"attachment","uuid":"q1","parentUuid":"r40","attachment":{"type":"queued_command","prompt":"Also check the README","source_uuid":"src1","commandMode":"prompt","origin":{"kind":"human"}}}"#,
    ].joined(separator: "\n")

    @Test func aPromptQueuedAboveACutStillShowsAsWaitingAndIsReplacedWhenItsDeliveryIsRead() throws {
        let lines = ClaudeSample.lines(Self.busyTurn(calls: 40))
        let enqueueOffset = lines[1].offset
        var reducer = ClaudeSample.reducer(lines)
        let cut = try #require(reducer.trimOffset(maxCount: 20, maxBytes: .max))
        #expect(cut > enqueueOffset, "the cut \(cut) kept the enqueue at \(enqueueOffset)")
        reducer.drop(before: cut)
        let bubble = ChatEntryID("queued:\(enqueueOffset)")
        let waiting = reducer.transcript(ChatProjectionContext(windowStart: cut, activity: .working))
        #expect(waiting.entries.contains { $0.id == bubble }, "the waiting prompt was lost by the cut")

        let more = ClaudeSample.lines(Self.busyTurn(calls: 40) + "\n" + Self.delivery)
        let tail = more.filter { $0.offset >= lines.last!.offset + UInt64(lines.last!.length) }
        reducer.append(tail)
        let delivered = reducer.transcript(ChatProjectionContext(windowStart: cut, activity: .working))
        #expect(!delivered.entries.contains { $0.id == bubble }, "the delivered prompt still shows as waiting")
        #expect(delivered.entries.contains { $0.id.rawValue == "user:src1" }, "the delivery shows no bubble")
        #expect(delivered.unrecordedEntryIDs.isEmpty)
    }

    @Test func aPromptTakenBackAfterACutIsNoLongerWaiting() throws {
        let lines = ClaudeSample.lines(Self.busyTurn(calls: 40))
        var reducer = ClaudeSample.reducer(lines)
        let cut = try #require(reducer.trimOffset(maxCount: 20, maxBytes: .max))
        reducer.drop(before: cut)
        let end = lines.last!.offset + UInt64(lines.last!.length)
        let removal = ClaudeSample.lines(Self.busyTurn(calls: 40) + "\n" + Self.delivery.components(separatedBy: "\n")[0])
            .filter { $0.offset >= end }
        reducer.append(removal)
        let after = reducer.transcript(ChatProjectionContext(windowStart: cut, activity: .working))
        #expect(!after.entries.contains { $0.id.rawValue.hasPrefix("queued:") })
    }

    @Test func queueOperationsCountTowardTheCapSoAFileOfThemStillCuts() throws {
        var lines = [#"{"type":"user","uuid":"p1","parentUuid":null,"message":{"role":"user","content":"Hello"},"promptSource":"typed","origin":{"kind":"human"}}"#]
        let text = String(repeating: "queued ", count: 300)
        for n in 1...400 {
            lines.append(#"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-10-16T15:39:24.530Z","content":"\#(text)\#(n)","sessionId":"s1"}"#)
            lines.append(#"{"type":"queue-operation","operation":"remove","timestamp":"2026-10-16T15:39:25.530Z","content":"\#(text)\#(n)","sessionId":"s1"}"#)
        }
        var reducer = ClaudeSample.reducer(ClaudeSample.lines(lines.joined(separator: "\n")))
        let held = reducer.index.queueOperations.count
        let cut = try #require(reducer.trimOffset(maxCount: .max, maxBytes: 256 << 10), "\(held) operations never cut")
        reducer.drop(before: cut)
        #expect(reducer.index.queueOperations.count < held / 2, "\(reducer.index.queueOperations.count) of \(held) operations remain")
    }

    private static func operationBytes(_ reducer: ClaudeTranscriptReducer, before offset: UInt64 = .max) -> Int {
        reducer.index.queueOperations.values.filter { $0.offset < offset }.reduce(0) { $0 + ($1.content?.utf8.count ?? 0) }
    }

    @Test func largeWaitingPromptsKeptAcrossRepeatedCutsStayWithinAByteBound() throws {
        var lines = [#"{"type":"user","uuid":"p1","parentUuid":null,"message":{"role":"user","content":"Hello"},"promptSource":"typed","origin":{"kind":"human"}}"#]
        for n in 1...20 {
            let text = String(repeating: "waiting ", count: 5_000) + "\(n)"
            lines.append(#"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-10-16T15:39:24.530Z","content":"\#(text)","sessionId":"s1"}"#)
            lines.append(
                #"{"type":"assistant","uuid":"a\#(n)","parentUuid":"p1","message":{"id":"m\#(n)","role":"assistant","content":[{"type":"text","text":"Working \#(n)"}]},"apiBlockIndex":0}"#)
        }
        let all = ClaudeSample.lines(lines.joined(separator: "\n"))
        var reducer = ClaudeSample.reducer(all)
        #expect(Self.operationBytes(reducer) > 600 << 10, "the fixture holds only \(Self.operationBytes(reducer)) bytes of prompts")
        for cut in stride(from: 10, to: all.count, by: 10) {
            reducer.drop(before: all[cut].offset)
            let above = Self.operationBytes(reducer, before: all[cut].offset)
            #expect(above <= 256 << 10, "\(above) bytes of prompts above a cut at \(cut)")
        }
        #expect(Self.operationBytes(reducer, before: all[all.count - 10].offset) > 0, "no waiting prompt was kept above the last cut")
    }

    private static func enqueueLine(_ content: String) -> String {
        #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-10-16T15:39:24.530Z","content":"\#(content)","sessionId":"s1"}"#
    }

    private static func reply(_ n: Int) -> String {
        #"{"type":"assistant","uuid":"a\#(n)","parentUuid":"p1","message":{"id":"m\#(n)","role":"assistant","content":[{"type":"text","text":"Working \#(n)"}]},"apiBlockIndex":0}"#
    }

    @Test func aWaitingShellPromptIsBudgetedByTheContentStoredNotTheShortTextItShowsAs() {
        var lines = [#"{"type":"user","uuid":"p1","parentUuid":null,"message":{"role":"user","content":"Hello"},"promptSource":"typed","origin":{"kind":"human"}}"#]
        let padding = String(repeating: "x", count: 40_000)
        for n in 1...20 {
            lines.append(Self.enqueueLine("<bash-input>echo \(n)</bash-input>\(padding)"))
            lines.append(Self.reply(n))
        }
        let all = ClaudeSample.lines(lines.joined(separator: "\n"))
        var reducer = ClaudeSample.reducer(all)
        #expect(Self.operationBytes(reducer) > 700 << 10)
        let last = all[all.count - 1].offset
        reducer.drop(before: last)
        let above = Self.operationBytes(reducer, before: last)
        #expect(above <= 256 << 10, "\(above) bytes of stored content were kept above the cut")
        #expect(above > 0, "no waiting prompt was kept")
    }

    @Test func promptsStillInsideTheWindowDoNotCrowdOutOlderWaitingOnes() {
        var lines = [#"{"type":"user","uuid":"p1","parentUuid":null,"message":{"role":"user","content":"Hello"},"promptSource":"typed","origin":{"kind":"human"}}"#]
        for n in 1...3 {
            lines.append(Self.enqueueLine("older prompt \(n)"))
            lines.append(Self.reply(n))
        }
        let padding = String(repeating: "x", count: 40_000)
        for n in 4...13 {
            lines.append(Self.enqueueLine("<bash-input>echo \(n)</bash-input>\(padding)"))
            lines.append(Self.reply(n))
        }
        let all = ClaudeSample.lines(lines.joined(separator: "\n"))
        var reducer = ClaudeSample.reducer(all)
        let cut = all[7].offset
        reducer.drop(before: cut)
        let older = reducer.index.queueOperations.values.filter { $0.offset < cut }.compactMap(\.content)
        #expect(older.count == 3, "\(older.count) of 3 older waiting prompts were kept")
    }

    @Test func queueOperationsCountTowardTheBrowseCapToo() throws {
        var lines = [#"{"type":"user","uuid":"p1","parentUuid":null,"message":{"role":"user","content":"Hello"},"promptSource":"typed","origin":{"kind":"human"}}"#]
        let text = String(repeating: "queued ", count: 300)
        for n in 1...400 {
            lines.append(#"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-10-16T15:39:24.530Z","content":"\#(text)\#(n)","sessionId":"s1"}"#)
            lines.append(#"{"type":"queue-operation","operation":"remove","timestamp":"2026-10-16T15:39:25.530Z","content":"\#(text)\#(n)","sessionId":"s1"}"#)
        }
        var reducer = ClaudeSample.reducer(ClaudeSample.lines(lines.joined(separator: "\n")))
        let held = reducer.index.queueOperations.count
        let cut = try #require(reducer.evictOffset(maxCount: .max, maxBytes: 256 << 10), "\(held) operations never evicted")
        reducer.drop(from: cut)
        #expect(reducer.index.queueOperations.count < held / 2, "\(reducer.index.queueOperations.count) of \(held) operations remain")
    }

    // MARK: Engine

    private static func engine(
        _ files: VirtualHostFiles, cache: VolatileChatTranscriptCache = VolatileChatTranscriptCache(),
        hostFiles: ChatHostFiles? = nil, pollBudget: Int? = nil
    ) throws -> ChatConversationEngine {
        var adapter = try #require(ChatTranscriptAdapter.standard(for: .claude))
        if let pollBudget { adapter.limits.pollBudget = pollBudget }
        return ChatConversationEngine(
            reference: ConversationReference(program: .claude, sessionID: session),
            cacheKey: ChatCacheKey(hostID: Self.hostID, herdrSession: "", program: .claude, conversationID: session),
            files: hostFiles ?? files.hostFiles(), cache: cache, adapter: adapter)
    }

    /// Holds the first status call after it is armed until it is released, as a read the Host answers late.
    private actor Gate {
        private var armed = false
        private var waiter: CheckedContinuation<Void, Never>?

        func arm() { armed = true }
        var isParked: Bool { waiter != nil }

        func pass() async {
            guard armed else { return }
            armed = false
            await withCheckedContinuation { waiter = $0 }
        }

        func release() {
            waiter?.resume()
            waiter = nil
        }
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

    private static func newest(_ snapshot: ChatConversationSnapshot) -> [ChatEntry] {
        Array(snapshot.transcript.entries.suffix(200))
    }

    @Test func aFollowedClaudeWindowOverItsCapLetsGoOfItsTopAndReadsItAgainOnRequest() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 2_500), at: Self.path)
        let trimming = try Self.engine(files)
        let keeping = try Self.engine(files)
        await trimming.setWindowLimit(count: 1_000, bytes: 1 << 20)
        await trimming.setBrowseEviction(false)
        await keeping.setBrowseEviction(false)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        let following = ChatProjectionContext(activity: .idle, followsTail: true)
        var trimmed = await Self.fill(trimming, to: 3_000, context: reading)
        var kept = await Self.fill(keeping, to: 3_000, context: reading)
        let heldBefore = trimmed.transcript.entries.count
        let startBefore = try #require(trimmed.windowStart)
        #expect(heldBefore >= 3_000)

        for _ in 0..<30 {
            await files.append(conversation.turn(), to: Self.path)
            trimmed = await trimming.poll(context: following)
            kept = await keeping.poll(context: reading)
        }

        let size = try #require(try await files.fileStatus(atPath: Self.path)?.size)
        #expect(trimmed.readOffset == size, "the trimmed engine reads to \(trimmed.readOffset) of \(size) bytes")
        #expect(kept.readOffset == size, "the untrimmed engine reads to \(kept.readOffset) of \(size) bytes")
        let startAfter = try #require(trimmed.windowStart)
        #expect(startAfter > startBefore, "the window still starts at \(startAfter)")
        #expect(trimmed.transcript.entries.count <= 1_100, "\(trimmed.transcript.entries.count) entries held while following")
        #expect(trimmed.transcript.entries.count >= 500, "the trim left only \(trimmed.transcript.entries.count) entries")
        #expect(trimmed.older == .available, "the head was not reached: \(trimmed.older)")
        #expect(Self.newest(trimmed) == Self.newest(kept), "the newest entries differ from a window that kept everything")

        let back = await trimming.loadOlder(context: reading, automatic: false)
        #expect(back.transcript.entries.count > trimmed.transcript.entries.count, "older history was not read again")
        #expect(back.windowStart ?? .max < startAfter)
        #expect(Self.newest(back) == Self.newest(kept))
    }

    @Test func aSavedDocumentIsNotJoinedBackAboveATrimmedWindow() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 2_500), at: Self.path)
        let cache = VolatileChatTranscriptCache()
        let first = try Self.engine(files, cache: cache)
        await first.setBrowseEviction(false)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        let filled = await Self.fill(first, to: 4_000, context: reading)
        await first.save(force: true)

        let reopened = try Self.engine(files, cache: cache)
        await reopened.setWindowLimit(count: 400, bytes: 1 << 20)
        let following = ChatProjectionContext(activity: .idle, followsTail: true)
        let restoredFromCache = await reopened.restore()
        #expect(restoredFromCache.isFromCache, "the engine found no saved document under its cache key")
        var snapshot = await reopened.open(directories: ["/home/dev/proj"], context: following)
        let restored = snapshot.transcript.entries.count
        let openedAt = try #require(snapshot.windowStart ?? filled.windowStart)
        #expect(filled.transcript.entries.count >= 4_000)
        #expect(restored >= 3_000, "the saved document was not restored: \(restored) entries on open")
        for _ in 0..<40 {
            await files.append(conversation.turn(), to: Self.path)
            snapshot = await reopened.poll(context: following)
        }
        let after = try #require(snapshot.windowStart)
        #expect(after > openedAt, "the window still starts at \(after) after the trim")
        #expect(
            snapshot.transcript.entries.count <= 1_100,
            "\(snapshot.transcript.entries.count) entries are shown after the window was trimmed over a saved document")
    }

    @Test func aWindowPagedBackThroughAClaudeSessionStaysUnderItsCapAndReadsTheTailAgainWhenTheTimelineFollowsIt() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 3_000), at: Self.path)
        let paging = try Self.engine(files)
        let keeping = try Self.engine(files)
        await paging.setWindowLimit(count: 1_000, bytes: 1 << 20)
        await paging.setBrowseEviction(true)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        let following = ChatProjectionContext(activity: .idle, followsTail: true)
        var snapshot = await paging.open(directories: ["/home/dev/proj"], context: reading)
        let tail = Self.newest(snapshot)
        var peak = 0
        var pages = 0
        var oldest = try #require(snapshot.windowStart)
        while snapshot.older != .reachedStart, pages < 400 {
            snapshot = await paging.loadOlder(context: reading, automatic: false)
            peak = max(peak, snapshot.transcript.entries.count)
            pages += 1
        }
        #expect(snapshot.older == .reachedStart, "the reader did not reach the start in \(pages) pages")
        oldest = try #require(snapshot.windowStart)
        #expect(oldest == 0, "the window starts at \(oldest)")
        #expect(peak <= 2_700, "a page left \(peak) entries held, the window and the live tail together")
        #expect(snapshot.transcript.entries.first?.id.rawValue == "user:p1", "the oldest entries were not reached")
        let live2 = await paging.holdsLiveTail
        #expect(live2, "the newest end was not let go of")
        #expect(Self.newest(snapshot) == tail, "the live tail does not show the newest entries the window opened with")

        let mark = await files.reads.count
        let still = await paging.poll(context: reading)
        let stray = await files.reads.dropFirst(mark).filter { $0.offset + 64 < still.readOffset }
        #expect(stray.isEmpty, "a poll read \(stray.count) ranges below the live tail while the reader was scrolled away")
        #expect(still.transcript.entries.count == snapshot.transcript.entries.count)

        await files.append(conversation.turn(), to: Self.path)
        let back = await paging.poll(context: following)
        let expected = await keeping.open(directories: ["/home/dev/proj"], context: following)
        #expect(Self.newest(back).last?.id.rawValue == "text:b3001", "the newest reply is not the last entry")
        #expect(back.transcript.entries.count <= 1_300, "\(back.transcript.entries.count) entries held at the tail")
        let keptPoll = await keeping.poll(context: following)
        #expect(Self.newest(back).suffix(20) == Self.newest(keptPoll).suffix(20))
        _ = expected
    }

    // MARK: Live tail while browsing

    private static func browse(_ engine: ChatConversationEngine, context: ChatProjectionContext) async throws
        -> ChatConversationSnapshot
    {
        var snapshot = await engine.open(directories: ["/home/dev/proj"], context: context)
        var pages = 0
        while !(await engine.holdsLiveTail), snapshot.older != .reachedStart, pages < 400 {
            snapshot = await engine.loadOlder(context: context, automatic: false)
            pages += 1
        }
        let live3 = await engine.holdsLiveTail
        #expect(live3, "no live tail after \(pages) pages")
        return snapshot
    }

    private static func browsingEngine(
        _ files: VirtualHostFiles, hostFiles: ChatHostFiles? = nil, pollBudget: Int? = nil
    ) async throws -> ChatConversationEngine {
        let engine = try Self.engine(files, hostFiles: hostFiles, pollBudget: pollBudget)
        await engine.setWindowLimit(count: 1_000, bytes: 1 << 20)
        await engine.setBrowseEviction(true)
        return engine
    }

    private static func tool(_ snapshot: ChatConversationSnapshot, _ call: String) -> ChatToolActivity.Status? {
        for entry in snapshot.transcript.entries.reversed() where entry.id.rawValue == "tool:\(call)" {
            if case .tool(let tool) = entry.content { return tool.status }
        }
        return nil
    }

    private static func promptNumbers(_ snapshot: ChatConversationSnapshot) -> [Int] {
        snapshot.transcript.entries.compactMap { entry in
            entry.id.rawValue.hasPrefix("user:p") ? Int(entry.id.rawValue.dropFirst("user:p".count)) : nil
        }
    }

    @Test func aReaderAtTheTopOfAPagedWindowSeesWhatTheAgentWritesMeanwhileWithTheRowsAboveUnmoved() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 3_000), at: Self.path)
        let engine = try await Self.browsingEngine(files)
        let reading = ChatProjectionContext(activity: .working, followsTail: false)
        var snapshot = try await Self.browse(engine, context: reading)
        let top = snapshot.transcript.entries.prefix(40).map(\.id)
        let start = snapshot.windowStart

        await files.append(conversation.begin(), to: Self.path)
        snapshot = await engine.poll(context: reading)
        #expect(Self.tool(snapshot, "toolu_3001") == .running, "the call the Agent began is not shown running")
        #expect(snapshot.transcript.entries.last?.id.rawValue == "tool:toolu_3001")

        await files.append(conversation.finish(), to: Self.path)
        snapshot = await engine.poll(context: reading)
        #expect(Self.tool(snapshot, "toolu_3001") == .succeeded, "the call that finished still shows \(String(describing: Self.tool(snapshot, "toolu_3001")))")
        #expect(snapshot.transcript.entries.last?.id.rawValue == "text:b3001")
        #expect(snapshot.transcript.entries.prefix(40).map(\.id) == top, "the rows at the top moved")
        #expect(snapshot.windowStart == start)
        let size = try #require(try await files.fileStatus(atPath: Self.path)?.size)
        #expect(snapshot.readOffset == size, "the snapshot reads to \(snapshot.readOffset) of \(size) bytes")
    }

    @Test func aGapSitsBetweenTheWindowAndTheLiveTailUntilPagingForwardJoinsThem() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 3_000), at: Self.path)
        let engine = try await Self.browsingEngine(files)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        var snapshot = try await Self.browse(engine, context: reading)
        #expect(snapshot.newer == .available, "the gap is reported as \(snapshot.newer)")
        let gap = snapshot.transcript.entries.firstIndex { $0.id.rawValue == "history-gap" }
        #expect(gap != nil, "no entry marks the gap")

        var peak = 0
        var pages = 0
        while snapshot.newer == .available, pages < 400 {
            snapshot = await engine.loadNewer(context: reading)
            peak = max(peak, snapshot.transcript.entries.count)
            pages += 1
        }
        #expect(snapshot.newer == .none, "the window did not reach the live tail in \(pages) pages")
        let live4 = await engine.holdsLiveTail
        #expect(!live4, "the live tail outlived the join")
        #expect(!snapshot.transcript.entries.contains { $0.id.rawValue == "history-gap" })
        let ids = snapshot.transcript.entries.map(\.id)
        #expect(Set(ids).count == ids.count, "an entry is shown twice")
        let numbers = Self.promptNumbers(snapshot)
        #expect(zip(numbers, numbers.dropFirst()).allSatisfy { $1 == $0 + 1 }, "a turn is missing between \(numbers.first ?? 0) and \(numbers.last ?? 0)")
        #expect(numbers.last == 3_000)
        #expect(peak <= 2_700, "\(peak) entries held while paging forward")
    }

    @Test func aFileRewrittenWhileTheReaderBrowsesStartsTheWindowOver() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 3_000), at: Self.path)
        let engine = try await Self.browsingEngine(files)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        let before = try await Self.browse(engine, context: reading)

        var fresh = Conversation()
        await files.write(fresh.data(turns: 50), at: Self.path)
        let after = await engine.poll(context: reading)
        let live5 = await engine.holdsLiveTail
        #expect(!live5, "the live tail outlived the file it read")
        #expect(after.layoutGeneration > before.layoutGeneration)
        #expect(Self.promptNumbers(after).last == 50)
        #expect(!after.transcript.entries.contains { $0.id.rawValue == "history-gap" })
    }

    @Test func theLiveTailBecomesTheWindowWhenTheTimelineFollowsTheTailAgain() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 3_000), at: Self.path)
        let engine = try await Self.browsingEngine(files)
        let keeping = try Self.engine(files)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        let following = ChatProjectionContext(activity: .idle, followsTail: true)
        _ = try await Self.browse(engine, context: reading)
        await files.append(conversation.turn(), to: Self.path)
        _ = await engine.poll(context: reading)

        let back = await engine.poll(context: following)
        let live6 = await engine.holdsLiveTail
        #expect(!live6)
        #expect(back.newer == .none)
        #expect(back.transcript.entries.count <= 1_300, "\(back.transcript.entries.count) entries held at the tail")
        let expected = await keeping.open(directories: ["/home/dev/proj"], context: following)
        #expect(Self.newest(back).suffix(40) == Self.newest(expected).suffix(40))
    }

    @Test func aLiveSegmentLongerThanAPollReadsJoinsWithoutResettingTheWindowOrSplittingACall() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 3_000), at: Self.path)
        let engine = try await Self.browsingEngine(files, pollBudget: 128 << 10)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        var snapshot = try await Self.browse(engine, context: reading)
        let generation = snapshot.layoutGeneration

        for _ in 0..<12 {
            for _ in 0..<30 { await files.append(conversation.turn(), to: Self.path) }
            snapshot = await engine.poll(context: reading)
        }
        await files.append(conversation.begin(), to: Self.path)
        snapshot = await engine.poll(context: reading)
        let live7 = await engine.holdsLiveTail
        #expect(live7)
        #expect(snapshot.layoutGeneration == generation, "a poll reset the window while the reader browsed")

        var pages = 0
        while snapshot.newer == .available, pages < 600 {
            snapshot = await engine.loadNewer(context: reading)
            pages += 1
        }
        #expect(snapshot.newer == .none, "the window did not take over from the live tail in \(pages) pages")
        #expect(snapshot.layoutGeneration == generation, "the join reset the window")
        let numbers = Self.promptNumbers(snapshot)
        #expect(zip(numbers, numbers.dropFirst()).allSatisfy { $1 == $0 + 1 }, "a turn is missing in the joined window")
        #expect(numbers.last == 3_361)
        let calls = snapshot.transcript.entries.compactMap { entry -> (String, ChatToolActivity.Status)? in
            if case .tool(let tool) = entry.content { (entry.id.rawValue, tool.status) } else { nil }
        }
        let unfinished = calls.filter { $0.1 != .succeeded }.map(\.0)
        #expect(unfinished == ["tool:toolu_3361"], "calls without a result after the join: \(unfinished)")
        #expect(snapshot.transcript.entries.count <= 1_400, "\(snapshot.transcript.entries.count) entries held after the join")
    }

    @Test func aPollOutAcrossAReopenDoesNotBringTheLiveTailBack() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 3_000), at: Self.path)
        let gate = Gate()
        let base = files.hostFiles()
        let gated = ChatHostFiles(
            status: { path in
                await gate.pass()
                return try await base.status(path)
            },
            list: base.list, read: base.read, home: base.home, accountDirectories: base.accountDirectories)
        let engine = try await Self.browsingEngine(files, hostFiles: gated)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        _ = try await Self.browse(engine, context: reading)

        await gate.arm()
        await files.append(conversation.turn(), to: Self.path)
        let parked = Task { await engine.poll(context: reading) }
        var waited = 0
        while !(await gate.isParked), waited < 300 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        let parkedAtHost = await gate.isParked
        #expect(parkedAtHost, "the poll never reached the Host")
        let reopened = await engine.open(directories: ["/home/dev/proj"], context: reading)
        let live8 = await engine.holdsLiveTail
        #expect(!live8)
        await gate.release()
        let late = await parked.value

        let live9 = await engine.holdsLiveTail
        #expect(!live9, "a read that was out across the reopen brought the live tail back")
        #expect(late.transcript.entries.count == reopened.transcript.entries.count)
        #expect(!late.transcript.entries.contains { $0.id.rawValue == "history-gap" })
    }

    @Test func twoPollsOfTheLiveTailInFlightTogetherDoNotRewindItsCursor() async throws {
        var conversation = Conversation()
        let files = VirtualHostFiles()
        await files.write(conversation.data(turns: 3_000), at: Self.path)
        let gate = Gate()
        let base = files.hostFiles()
        let gated = ChatHostFiles(
            status: base.status, list: base.list,
            read: { range in
                await gate.pass()
                return try await base.read(range)
            },
            home: base.home, accountDirectories: base.accountDirectories)
        let engine = try await Self.browsingEngine(files, hostFiles: gated)
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        _ = try await Self.browse(engine, context: reading)

        await files.append(conversation.turn(), to: Self.path)
        await gate.arm()
        let first = Task { await engine.poll(context: reading) }
        var waited = 0
        while !(await gate.isParked), waited < 300 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        let parkedAtRead = await gate.isParked
        #expect(parkedAtRead, "the first poll never reached a read")
        await files.append(conversation.turn(), to: Self.path)
        let second = await engine.poll(context: reading)
        let size = try #require(try await files.fileStatus(atPath: Self.path)?.size)
        #expect(second.readOffset == size)
        await gate.release()
        let late = await first.value

        #expect(late.readOffset == size, "the poll that finished last rewound the cursor to \(late.readOffset) of \(size)")
        #expect(Self.promptNumbers(late).last == 3_002)
    }
}
#endif
