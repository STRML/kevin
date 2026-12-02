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
    private static let path = "/home/dev/.claude/projects/-home-dev-proj/\(session).jsonl"

    /// Turns of five records each: a prompt, a Bash call, its result, a reply and the turn's end.
    private struct Conversation {
        private var count = 0
        private var leaf: String?

        private func parent() -> String { leaf.map { "\"\($0)\"" } ?? "null" }

        mutating func turn(resultBytes: Int = 1_500) -> String {
            count += 1
            let n = count
            let output = String(repeating: "output ", count: resultBytes / 7)
            let lines = [
                #"{"type":"user","uuid":"p\#(n)","parentUuid":\#(parent()),"message":{"role":"user","content":"Run step \#(n)"},"promptSource":"typed","origin":{"kind":"human"}}"#,
                #"{"type":"assistant","uuid":"a\#(n)","parentUuid":"p\#(n)","message":{"id":"m\#(n)a","role":"assistant","content":[{"type":"tool_use","id":"toolu_\#(n)","name":"Bash","input":{"command":"make step\#(n)","description":"Run step \#(n)"}}]},"apiBlockIndex":0}"#,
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

    // MARK: Engine

    private static func engine(_ files: VirtualHostFiles, cache: VolatileChatTranscriptCache = VolatileChatTranscriptCache())
        throws -> ChatConversationEngine
    {
        ChatConversationEngine(
            reference: ConversationReference(program: .claude, sessionID: session),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .claude, conversationID: session),
            files: files.hostFiles(), cache: cache, adapter: try #require(ChatTranscriptAdapter.standard(for: .claude)))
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
        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        let filled = await Self.fill(first, to: 4_000, context: reading)
        await first.save(force: true)

        let reopened = try Self.engine(files, cache: cache)
        await reopened.setWindowLimit(count: 1_000, bytes: 1 << 20)
        let following = ChatProjectionContext(activity: .idle, followsTail: true)
        var snapshot = await reopened.open(directories: ["/home/dev/proj"], context: following)
        for _ in 0..<40 {
            await files.append(conversation.turn(), to: Self.path)
            snapshot = await reopened.poll(context: following)
        }
        #expect(filled.transcript.entries.count >= 4_000)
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
        #expect(peak <= 1_100, "a page left \(peak) entries held")
        #expect(snapshot.transcript.entries.first?.id.rawValue == "user:p1", "the oldest entries were not reached")
        #expect(Self.newest(snapshot) != tail, "the newest end was not let go of")

        let mark = await files.reads.count
        let still = await paging.poll(context: reading)
        #expect(await files.reads.count == mark, "a poll read the Host while the reader was scrolled away")
        #expect(still.transcript.entries.count == snapshot.transcript.entries.count)

        await files.append(conversation.turn(), to: Self.path)
        let back = await paging.poll(context: following)
        let expected = await keeping.open(directories: ["/home/dev/proj"], context: following)
        #expect(Self.newest(back).last?.id.rawValue == "text:b3001", "the newest reply is not the last entry")
        #expect(back.transcript.entries.count <= 1_100, "\(back.transcript.entries.count) entries held at the tail")
        #expect(Self.newest(back).suffix(20) == Self.newest(await keeping.poll(context: following)).suffix(20))
        _ = expected
    }
}
#endif
