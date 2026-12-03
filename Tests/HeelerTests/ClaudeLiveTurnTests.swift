import Foundation
import Testing

@testable import Heeler

/// A prompt the user just sent, then the records Claude Code appends while it works (silent thinking that took 20 s,
/// a Bash call, its result, a to-do update): one poll of the engine must put each of them on the timeline.
@MainActor
@Suite("Claude live turn", .serialized)
struct ClaudeLiveTurnTests {
    private static let session = "00000000-0000-4000-8000-0000000000dd"
    private static let hostID = UUID()
    private static let path = "/home/dev/.claude/projects/-home-dev-proj/\(session).jsonl"
    private static let working = ChatProjectionContext(activity: .working, followsTail: true)

    private static let finishedTurn = #"""
        {"type":"user","uuid":"p1","parentUuid":null,"timestamp":"2026-10-16T15:30:00.000Z","message":{"role":"user","content":"Hello"},"promptSource":"typed","origin":{"kind":"human"}}
        {"type":"assistant","uuid":"a1","parentUuid":"p1","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"Hi."}]},"apiBlockIndex":0}
        {"type":"system","subtype":"turn_duration","uuid":"t1","parentUuid":"a1","durationMs":900}
        """#

    private static let prompt = #"""
        {"type":"user","uuid":"p2","parentUuid":"t1","timestamp":"2026-10-16T15:33:48.638Z","message":{"role":"user","content":"Yes build it all"},"promptSource":"typed","origin":{"kind":"human"}}
        """#

    private static let work = #"""
        {"type":"assistant","uuid":"a2","parentUuid":"p2","timestamp":"2026-10-16T15:34:09.000Z","thinkingDurationMs":20600,"message":{"id":"m2","role":"assistant","content":[{"type":"thinking","thinking":"","signature":"EuYBCkQIBxgCKkA"}]},"apiBlockIndex":0}
        {"type":"assistant","uuid":"a3","parentUuid":"a2","timestamp":"2026-10-16T15:34:10.000Z","message":{"id":"m2","role":"assistant","content":[{"type":"tool_use","id":"toolu_make","name":"Bash","input":{"command":"cat Makefile","description":"Read the Makefile"}}]},"apiBlockIndex":1}
        {"type":"user","uuid":"r3","parentUuid":"a3","timestamp":"2026-10-16T15:34:11.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_make","content":"all:"}]},"toolUseResult":{"stdout":"all:","stderr":"","interrupted":false}}
        {"type":"assistant","uuid":"a4","parentUuid":"r3","timestamp":"2026-10-16T15:34:12.000Z","message":{"id":"m3","role":"assistant","content":[{"type":"tool_use","id":"toolu_todo","name":"TodoWrite","input":{"todos":[{"content":"Inspect the build","status":"in_progress","activeForm":"Inspecting the build"},{"content":"Run the patcher","status":"pending","activeForm":"Running the patcher"}]}}]},"apiBlockIndex":0}
        """#

    private static func engine(_ files: VirtualHostFiles, cache: VolatileChatTranscriptCache) throws
        -> ChatConversationEngine
    {
        let adapter = try #require(ChatTranscriptAdapter.standard(for: .claude))
        return ChatConversationEngine(
            reference: ConversationReference(program: .claude, sessionID: session),
            cacheKey: ChatCacheKey(hostID: hostID, herdrSession: "", program: .claude, conversationID: session),
            files: files.hostFiles(), cache: cache, adapter: adapter)
    }

    private static func ids(_ output: ChatTimelineProjection.Output) -> [String] {
        output.rows.map { row in
            switch row.id {
            case .entry(let id): id.rawValue
            case .liveTurn: "[working]"
            default: "[header]"
            }
        }
    }

    private static func projection(_ snapshot: ChatConversationSnapshot) async -> ChatTimelineProjection.Output {
        let rows = await ChatRowBuilder().rows(for: ChatTimelineInput(entries: snapshot.transcript.entries))
        return ChatTimelineProjection.project(
            rows, turns: snapshot.transcript.turns, signals: ChatTurnSignals(activity: .working), open: [])
    }

    /// `fromCache` opens the engine over a saved document that ends at the prompt, as a Chat does when the app
    /// comes back to it; otherwise the engine reads the file itself.
    @Test(arguments: [false, true])
    func theRecordsAppendedAfterAPromptAreOnTheTimelineAfterOnePoll(fromCache: Bool) async throws {
        let files = VirtualHostFiles()
        let cache = VolatileChatTranscriptCache()
        await files.write(Data((Self.finishedTurn + "\n" + Self.prompt + "\n").utf8), at: Self.path)
        let first = try Self.engine(files, cache: cache)
        _ = await first.open(directories: ["/home/dev/proj"], context: Self.working)
        await first.save(force: true)

        let engine = fromCache ? try Self.engine(files, cache: cache) : first
        if fromCache {
            let restored = await engine.restore()
            #expect(restored.isFromCache, "the engine found no saved document")
            _ = await engine.open(directories: ["/home/dev/proj"], context: Self.working)
        }
        await files.append(Data((Self.work + "\n").utf8), to: Self.path)
        let snapshot = await engine.poll(context: Self.working)

        #expect(!snapshot.isFromCache)
        let output = await Self.projection(snapshot)
        let shown = Self.ids(output)
        let afterPrompt = try #require(shown.firstIndex(of: "user:p2").map { Array(shown[($0 + 1)...]) })
        #expect(afterPrompt.first == "[working]", "rows after the prompt: \(shown)")
        #expect(afterPrompt.contains("think:a2"), "the silent thinking is missing: \(shown)")
        #expect(afterPrompt.contains("tool:toolu_todo"), "the newest call, the to-do update, is missing: \(shown)")
        // The Bash call before it folds into a running group's header.
        #expect(afterPrompt.contains("tool:toolu_make") || afterPrompt.contains("[header]"), "no row for the Bash call: \(shown)")

        guard case .turnHeader(let header)? = output.rows.first(where: { $0.id == .liveTurn })?.content else {
            Issue.record("no working header in \(shown)")
            return
        }
        #expect(header.liveStep == "Inspect the build")
        #expect(header.todoProgress == ChatTodoProgress(done: 0, total: 2))
    }
}
