#if DEBUG
import Darwin
import Foundation
import Testing

@testable import Heeler

/// The Antigravity transcript behind the user's crashing tab has 13,565 steps in 32 MB, with records up to 196 KB. This
/// builds a synthetic one of that shape (never his text) at a quarter, half, one and two times that length, opens it
/// through the real engine, and appends 50 steps. It prints what each phase read, cost and held, and fails when any
/// of them grows with the file: the Chat of a long conversation may only cost what its window costs.
@MainActor
@Suite("Antigravity long transcript", .serialized)
struct AgyLongTranscriptTests {
    private static let fullSteps = 13_565
    private static let scales: [(label: String, steps: Int)] = [
        ("0.25", fullSteps / 4), ("0.5", fullSteps / 2), ("1", fullSteps), ("2", fullSteps * 2),
    ]
    private static let id = "00000000-0000-4000-8000-0000000000aa"
    private static let path = "/home/dev/.gemini/antigravity-cli/brain/\(id)/.system_generated/logs/transcript_full.jsonl"

    // MARK: The file

    private struct Builder {
        var rng = SwarmPerfFixture.Generator(state: 0xA6)
        var index = 0
        var clock = Date(timeIntervalSince1970: 1_793_000_000)
        private var lorem: String

        init() {
            var seed = SwarmPerfFixture.Generator(state: 5)
            lorem = (0..<4_096).map { _ in SwarmPerfFixture.words[seed.next(SwarmPerfFixture.words.count)] }
                .joined(separator: " ")
        }

        /// JSON-safe text of exactly `bytes` bytes, with `\n` escapes in it, differing by `salt`.
        private func text(bytes: Int, salt: Int) -> String {
            var out = ""
            out.reserveCapacity(bytes + 64)
            var cursor = (salt &* 7_919) % max(1, lorem.utf8.count / 2)
            let characters = Array(lorem.utf8)
            while out.utf8.count < bytes {
                let slice = characters[cursor..<min(characters.count, cursor + 240)]
                out += String(decoding: slice, as: UTF8.self) + "\\n"
                cursor = (cursor + 240) % (characters.count - 240)
            }
            return out
        }

        private mutating func size() -> Int {
            switch rng.next(1_000) {
            case 0..<8: 120_000 + rng.next(76_000)
            case 8..<60: 6_000 + rng.next(14_000)
            default: 200 + rng.next(1_300)
            }
        }

        private mutating func stamp() -> String {
            clock.addTimeInterval(4)
            return clock.formatted(Date.ISO8601FormatStyle())
        }

        private mutating func head(_ type: String, source: String) -> String {
            defer { index += 1 }
            return #"{"step_index":\#(index),"source":"\#(source)","type":"\#(type)","status":"DONE","created_at":"\#(stamp())""#
        }

        mutating func prompt() -> String {
            let body = text(bytes: 120 + rng.next(400), salt: index)
            return head("USER_INPUT", source: "USER_EXPLICIT")
                + #","content":"<USER_REQUEST>\n\#(body)\n</USER_REQUEST>"}"# + "\n"
        }

        mutating func plannerWithCall() -> (line: String, size: Int) {
            let bytes = size()
            let kind = rng.next(4)
            let thinking = text(bytes: 300 + rng.next(900), salt: index)
            let call: String
            switch kind {
            case 0:
                call = #"{"name":"write_to_file","args":{"TargetFile":"/work/proj/src/f\#(index).swift","CodeContent":"\#(text(bytes: bytes, salt: index))","toolSummary":"Write a file"}}"#
            case 1:
                call = #"{"name":"run_command","args":{"CommandLine":"swift test --filter T\#(index)","Cwd":"/work/proj","toolSummary":"Run the tests"}}"#
            case 2:
                call = #"{"name":"grep_search","args":{"Query":"needle\#(index)","SearchPath":"/work/proj","toolSummary":"Search"}}"#
            default:
                call = #"{"name":"view_file","args":{"AbsolutePath":"/work/proj/src/f\#(index).swift","toolSummary":"View a file"}}"#
            }
            let line = head("PLANNER_RESPONSE", source: "MODEL")
                + #","input_tokens":100,"cache_read_tokens":0,"output_tokens":10,"thinking":"\#(thinking)","tool_calls":[\#(call)]}"# + "\n"
            return (line, kind)
        }

        mutating func result() -> String {
            let bytes = size()
            let body = text(bytes: bytes, salt: index)
            return head("GENERIC", source: "MODEL")
                + #","content":"Created At: 2026-11-08T00:20:10+08:00\nCompleted At: 2026-11-08T00:20:12+08:00\n\#(body)"}"# + "\n"
        }

        mutating func reply() -> String {
            head("PLANNER_RESPONSE", source: "MODEL")
                + #","input_tokens":100,"cache_read_tokens":0,"output_tokens":10,"content":"\#(text(bytes: 400 + rng.next(1_200), salt: index))"}"#
                + "\n"
        }

        /// A conversation of `steps` steps: a prompt, a run of call and result pairs, a reply, again.
        mutating func conversation(steps: Int) -> Data {
            var out = Data()
            while index < steps {
                out.append(Data(prompt().utf8))
                for _ in 0..<(2 + rng.next(10)) where index < steps - 2 {
                    out.append(Data(plannerWithCall().line.utf8))
                    out.append(Data(result().utf8))
                }
                out.append(Data(reply().utf8))
            }
            return out
        }

        /// `count` more steps a turn in progress writes.
        mutating func tail(steps count: Int) -> [Data] {
            (0..<count).map { step in
                step % 2 == 0 ? Data(plannerWithCall().line.utf8) : Data(result().utf8)
            }
        }
    }

    // MARK: Measuring

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }

    private static func footprintMB() -> Double {
        #if targetEnvironment(simulator)
            malloc_zone_pressure_relief(nil, 0)
            guard let sample = try? ProcessMemorySample.current() else { return 0 }
            return Double(sample.footprintBytes) / 1_048_576
        #else
            return 0
        #endif
    }

    private struct Run {
        var steps: Int
        var rows: Int
        var fileMB: Double
        var openRequestedMB: Double
        var openMs: Double
        var rowsMs: Double
        var entries: Int
        var openMB: Double
        var appendMeanMs: Double
        var appendWorstMs: Double
        var appendRequestedMB: Double
        var afterAppendsMB: Double
        var autoRequestedMB: Double
        var autoMs: Double
        var userRequestedMB: Double
        var userMs: Double
        var entriesAfterOlder: Int
        var afterOlderMB: Double
        var olderAppendMeanMs: Double
        var olderAppendWorstMs: Double
        var olderAppendRequestedMB: Double
        var releasedMB: Double
    }

    private struct AppendCost {
        var mean: Double
        var worst: Double
        var requestedMB: Double
    }

    private static func loadOlder(
        _ engine: ChatConversationEngine, context: ChatProjectionContext, automatic: Bool
    ) async -> ChatConversationSnapshot {
        var snapshot = await engine.loadOlder(context: context, automatic: automatic)
        var pages = 1
        while snapshot.older == .loading, pages < 400 {
            snapshot = await engine.loadOlder(context: context, automatic: automatic)
            pages += 1
        }
        #expect(snapshot.older != .loading, "an older-history request was still loading after \(pages) pages")
        return snapshot
    }

    private static func appends(
        _ builder: inout Builder, files: VirtualHostFiles, engine: ChatConversationEngine,
        rowBuilder: ChatRowBuilder, context: ChatProjectionContext, revision: inout Int
    ) async -> (cost: AppendCost, last: ChatConversationSnapshot?) {
        var worst = 0.0
        var total = 0.0
        var last: ChatConversationSnapshot?
        let readsBefore = await files.reads.count
        for chunk in builder.tail(steps: 50) {
            await files.append(chunk, to: path)
            let expectedEnd = await UInt64(files.contents(of: path)?.count ?? 0)
            let start = ContinuousClock.now
            let snapshot = await engine.poll(context: context)
            #expect(snapshot.readOffset == expectedEnd, "a poll read to \(snapshot.readOffset) of \(expectedEnd) bytes")
            #expect(snapshot.phase == .following(path: path))
            revision += 1
            _ = await rowBuilder.rows(for: ChatTimelineInput(entries: snapshot.transcript.entries, entriesRevision: revision))
            let cost = milliseconds(since: start)
            worst = max(worst, cost)
            total += cost
            last = snapshot
        }
        let read = await files.reads.dropFirst(readsBefore).reduce(0) { $0 + $1.maxBytes }
        return (AppendCost(mean: total / 50, worst: worst, requestedMB: Double(read) / 1_048_576), last)
    }

    private static func run(steps: Int, label: String) async throws -> Run {
        var builder = Builder()
        let data = builder.conversation(steps: steps)
        return try await run(data: data, steps: steps, builder: builder, label: label)
    }

    private static func run(data: Data, steps: Int, builder: Builder, label: String) async throws -> Run {
        var builder = builder
        let files = VirtualHostFiles()
        await files.write(data, at: path)
        let baseline = footprintMB()
        var opened: ChatConversationSnapshot?
        var engine: ChatConversationEngine? = ChatConversationEngine(
            reference: ConversationReference(program: .agy, sessionID: id),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .agy, conversationID: id),
            files: files.hostFiles(), cache: VolatileChatTranscriptCache(), adapter: .agy)
        let context = ChatProjectionContext(activity: .idle)

        let openStart = ContinuousClock.now
        opened = await engine!.open(directories: ["/home/dev/proj"], context: context)
        let openMs = milliseconds(since: openStart)
        #expect(opened?.phase == .following(path: path), "the engine did not follow the transcript: \(String(describing: opened?.phase))")
        #expect(!(opened?.transcript.entries.isEmpty ?? true), "opening the transcript showed no entries")
        let openRead = await files.reads.reduce(0) { $0 + $1.maxBytes }
        var rowBuilder: ChatRowBuilder? = ChatRowBuilder()
        let rowsStart = ContinuousClock.now
        var rowCount = await rowBuilder!.rows(for: ChatTimelineInput(entries: opened!.transcript.entries, entriesRevision: 1)).count
        let rowsMs = milliseconds(since: rowsStart)
        let afterOpen = footprintMB()

        var revision = 1
        let first: AppendCost
        do {
            let result = await appends(
                &builder, files: files, engine: engine!, rowBuilder: rowBuilder!, context: context, revision: &revision)
            first = result.cost
            opened = result.last
        }
        let afterAppends = footprintMB()
        let entries = opened?.transcript.entries.count ?? 0

        var mark = await files.reads.count
        var phaseStart = ContinuousClock.now
        opened = await loadOlder(engine!, context: context, automatic: true)
        let autoMs = milliseconds(since: phaseStart)
        let autoRead = await files.reads.dropFirst(mark).reduce(0) { $0 + $1.maxBytes }
        mark = await files.reads.count
        phaseStart = ContinuousClock.now
        for _ in 0..<3 {
            opened = await loadOlder(engine!, context: context, automatic: false)
        }
        let userMs = milliseconds(since: phaseStart)
        let userRead = await files.reads.dropFirst(mark).reduce(0) { $0 + $1.maxBytes }
        revision += 1
        rowCount = await rowBuilder!.rows(for: ChatTimelineInput(entries: opened!.transcript.entries, entriesRevision: revision)).count
        let entriesAfterOlder = opened?.transcript.entries.count ?? 0
        let afterOlder = footprintMB()
        let older: AppendCost
        do {
            older = await appends(
                &builder, files: files, engine: engine!, rowBuilder: rowBuilder!, context: context, revision: &revision
            ).cost
        }
        engine = nil
        rowBuilder = nil
        opened = nil
        try await Task.sleep(for: .milliseconds(200))
        let released = footprintMB()
        let result = Run(
            steps: steps, rows: rowCount, fileMB: Double(data.count) / 1_048_576, openRequestedMB: Double(openRead) / 1_048_576,
            openMs: openMs, rowsMs: rowsMs, entries: entries, openMB: afterOpen - baseline, appendMeanMs: first.mean,
            appendWorstMs: first.worst, appendRequestedMB: first.requestedMB, afterAppendsMB: afterAppends - baseline,
            autoRequestedMB: Double(autoRead) / 1_048_576, autoMs: autoMs, userRequestedMB: Double(userRead) / 1_048_576, userMs: userMs,
            entriesAfterOlder: entriesAfterOlder, afterOlderMB: afterOlder - baseline, olderAppendMeanMs: older.mean,
            olderAppendWorstMs: older.worst, olderAppendRequestedMB: older.requestedMB, releasedMB: released - baseline)
        print(
            "TIMING agy.long scale=\(label) steps=\(steps) rows=\(result.rows) fileMB=\(result.fileMB) openRequestedMB=\(result.openRequestedMB) "
                + "openMs=\(result.openMs) rowsMs=\(result.rowsMs) entries=\(result.entries) appendMeanMs=\(result.appendMeanMs) "
                + "appendWorstMs=\(result.appendWorstMs) appendRequestedMB=\(result.appendRequestedMB)")
        print(
            "GROWTH agy.long scale=\(label) afterOpenMB=\(result.openMB) afterAppendsMB=\(result.afterAppendsMB) "
                + "afterOlderMB=\(result.afterOlderMB) afterReleaseMB=\(result.releasedMB)")
        print(
            "TIMING agy.long.older scale=\(label) autoRequestedMB=\(result.autoRequestedMB) autoMs=\(result.autoMs) "
                + "userRequestedMB=\(result.userRequestedMB) userMs=\(result.userMs) entries=\(result.entries)->\(result.entriesAfterOlder) "
                + "appendMeanMs=\(result.olderAppendMeanMs) appendWorstMs=\(result.olderAppendWorstMs) "
                + "appendRequestedMB=\(result.olderAppendRequestedMB)")
        return result
    }

    /// `HEELER_AGY_TRANSCRIPT` names a copy of a real `transcript_full.jsonl` outside the repo; without it this
    /// test does nothing, and no real transcript is ever committed.
    @Test func aRealTranscriptCopyOpensAndFollowsWithinTheSameBounds() async throws {
        guard let path = ProcessInfo.processInfo.environment["HEELER_AGY_TRANSCRIPT"] else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let steps = data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        var builder = Builder()
        builder.index = steps
        let result = try await Self.run(data: data, steps: steps, builder: builder, label: "real")
        #expect(result.openRequestedMB <= 12, "opening a \(result.fileMB) MB transcript read \(result.openRequestedMB) MB")
        #expect(result.appendRequestedMB <= 12, "50 appends read \(result.appendRequestedMB) MB")
    }

    @Test func openingAndFollowingALongTranscriptCostsWhatItsWindowCostsAtEveryLength() async throws {
        var runs: [(label: String, run: Run)] = []
        for scale in Self.scales {
            runs.append((scale.label, try await Self.run(steps: scale.steps, label: scale.label)))
        }
        let small = try #require(runs.first).run
        let large = try #require(runs.last).run
        #expect(large.entriesAfterOlder > large.entries, "paging older history added no entries at x2")
        #expect(large.fileMB >= small.fileMB * 6, "the file grew \(small.fileMB) to \(large.fileMB) MB")
        for (label, run) in runs {
            #expect(run.openRequestedMB <= 12, "opening a \(run.fileMB) MB transcript (x\(label)) read \(run.openRequestedMB) MB")
            #expect(run.appendRequestedMB <= 12, "50 appends to x\(label) read \(run.appendRequestedMB) MB")
            #expect(run.autoRequestedMB <= 12, "the automatic older search at x\(label) read \(run.autoRequestedMB) MB")
            #expect(run.olderAppendRequestedMB <= 12, "50 appends over the loaded history at x\(label) read \(run.olderAppendRequestedMB) MB")
            let perEntryBefore = run.appendMeanMs / Double(max(run.entries, 1))
            let perEntryAfter = run.olderAppendMeanMs / Double(max(run.entriesAfterOlder, 1))
            #expect(
                perEntryAfter <= perEntryBefore * 2 + 0.05,
                "an append costs \(perEntryAfter) ms per entry over \(run.entriesAfterOlder) loaded entries at x\(label) against \(perEntryBefore) ms over \(run.entries)")
        }
        #expect(large.openMs <= small.openMs * 2.5 + 250, "open \(large.openMs) ms at x2 against \(small.openMs) ms at x0.25")
        #expect(large.appendMeanMs <= small.appendMeanMs * 2.5 + 40, "append \(large.appendMeanMs) ms at x2 against \(small.appendMeanMs) ms at x0.25")
        #expect(large.entries <= small.entries * 3 + 400, "\(large.entries) entries at x2 against \(small.entries) at x0.25")
        #expect(large.afterAppendsMB <= small.afterAppendsMB * 2 + 60, "\(large.afterAppendsMB) MB at x2 against \(small.afterAppendsMB) MB at x0.25")
    }
}
#endif
