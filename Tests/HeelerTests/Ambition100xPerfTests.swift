import Foundation
import Synchronization
import Testing
import UIKit

@testable import Heeler

/// Production-sized /100x /ambition benchmark suite measuring four major
/// Chat open/scrollback/streaming hot paths:
/// 1. ProjectedTranscriptSource verbatim blob hydration waterfall (Codex/OMP open & paging)
/// 2. ClaudeTranscriptReducer streaming poll loop on a 2,000-record multi-turn session
/// 3. CodexRolloutReducer streaming poll loop on a 2,000-line paginated rollout
/// 4. ProjectedTranscriptSource -> Agy/Claude reducer ingestion across 300-row scrollback pages
@MainActor
@Suite("Ambition 100x perf", .serialized)
struct Ambition100xPerfTests {
    private static func elapsedMs(_ start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000
    }

    // MARK: - 1. Projected Blob Hydration Waterfall

    @Test func projectedVerbatimBlobHydrationWaterfall() async throws {
        // Production-sized Codex session open: 16 non-contiguous spans (>64 KiB apart,
        // so they cannot be coalesced into one blob) + 4 oversized (>512 KiB) rows,
        // plus head fetch (seq 0 not in tail window), over a simulated 30 ms network RTT.
        let rttMs: UInt64 = 30
        let codexPath = "/home/dev/.codex/sessions/2026/12/08/rollout-ambition-perf.jsonl"
        let headerLine = Data(
            #"{"timestamp":"2026-12-08T12:00:00.000Z","type":"session_meta","payload":{"id":"ambition-codex","cwd":"/home/dev/proj","history_mode":"paginated"}}"#
                .utf8
        ) + Data([0x0A])

        let normalLine = Data(
            #"{"timestamp":"2026-12-08T12:01:00.000Z","type":"event_msg","ordinal":100,"payload":{"type":"agent_message","message":"Chunk payload"}}"#
                .utf8
        ) + Data([0x0A])

        let oversizedPrefix = Data(
            #"{"timestamp":"2026-12-08T12:01:01.000Z","type":"event_msg","ordinal":200,"payload":{"type":"agent_message","message":""#
                .utf8
        ) + Data(repeating: 0x41, count: 4_096) + Data(#""}}"#.utf8) + Data([0x0A])

        var rowJSONs: [String] = []
        var blobsByOffset: [UInt64: Data] = [0: headerLine]
        var cursor: UInt64 = 100_000
        var seq = 100

        // 16 disjoint normal spans separated by 80 KiB (>64 KiB maxBatchGapBytes)
        for _ in 0..<16 {
            let lineLen = UInt64(normalLine.count - 1)
            blobsByOffset[cursor] = normalLine
            rowJSONs.append(
                #"{"seq":\#(seq),"byteOff":\#(cursor),"byteLen":\#(lineLen),"type":"event_msg","role":"assistant"}"#
            )
            seq += 1
            cursor += lineLen + 1 + 80_000
        }

        // 4 oversized rows (>512 KiB)
        for _ in 0..<4 {
            let fakeLen: UInt64 = 600_000
            blobsByOffset[cursor] = oversizedPrefix
            rowJSONs.append(
                #"{"seq":\#(seq),"byteOff":\#(cursor),"byteLen":\#(fakeLen),"type":"event_msg","role":"assistant"}"#
            )
            seq += 1
            cursor += fakeLen + 1 + 10_000
        }

        let fileSize = cursor + 1_024
        let tailBody = Data(
            """
            {
              "path": "\(codexPath)",
              "fileSize": \(fileSize),
              "totalRows": \(seq),
              "nextSeq": \(seq),
              "hasMore": true,
              "rows": [\(rowJSONs.joined(separator: ","))]
            }
            """.utf8
        )

        let blobMap = blobsByOffset
        let blobCount = Mutex(0)
        let inFlight = Mutex(0)
        let maxConcurrency = Mutex(0)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9999}"#.utf8))
                case "/v1/tail":
                    return .init(statusCode: 200, body: tailBody)
                case "/v1/blob":
                    let current = inFlight.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    maxConcurrency.withLock { m in
                        if current > m { m = current }
                    }
                    blobCount.withLock { $0 += 1 }
                    defer { inFlight.withLock { $0 -= 1 } }
                    try await Task.sleep(for: .milliseconds(rttMs))
                    let off = req.queryItems.first(where: { $0.name == "offset" })?.value.flatMap(UInt64.init) ?? 0
                    let len = req.queryItems.first(where: { $0.name == "length" })?.value.flatMap(Int.init) ?? 0
                    if let payload = blobMap[off] {
                        let slice = payload.prefix(min(len, payload.count))
                        return .init(statusCode: 200, body: Data(slice))
                    }
                    return .init(statusCode: 404, body: Data())
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        let files = ChatHostFiles(
            status: { _ in nil },
            list: { _ in nil },
            read: { _ in throw TransportError.hostFileUnreadable(status: 2) },
            home: { "/home/dev" }
        )

        var source = ProjectedTranscriptSource(
            program: .codex,
            sessionID: "ambition-codex",
            explicitPath: codexPath,
            client: client
        )

        let start = ContinuousClock.now
        let lines = try await source.open(files)
        let ms = Self.elapsedMs(start)
        let blobs = blobCount.withLock { $0 }
        let peak = maxConcurrency.withLock { $0 }
        print("TIMING ambition.blobHydrationWaterfall ms=\(String(format: "%.1f", ms)) lines=\(lines?.count ?? 0) blobs=\(blobs) maxConcurrency=\(peak)")
        #expect(lines?.count == 20)
        #expect(blobs == 21)
        #expect(peak >= 4, "Expected parallel blob hydration, got maxConcurrency=\(peak)")
        #expect(ms < 250.0, "Blob hydration waterfall regressed: \(ms) ms (was 659.4 ms serial)")
    }

    // MARK: - 2. Claude Streaming Polls on 2,000-Record Session

    private static func makeClaudeSessionLines(turns: Int) -> [ChatLine] {
        var lines: [ChatLine] = []
        lines.reserveCapacity(turns * 5)
        var offset: UInt64 = 0
        var prevUUID: String? = nil

        func appendJSON(_ json: String) {
            let data = Data(json.utf8)
            lines.append(ChatLine(offset: offset, data: data))
            offset += UInt64(data.count) + 1
        }

        for turn in 0..<turns {
            let tsBase = "2026-12-08T10:\(String(format: "%02d", (turn / 60) % 60)):\(String(format: "%02d", turn % 60))"
            let userUUID = "u-\(turn)"
            let thinkUUID = "th-\(turn)"
            let toolUseUUID = "tu-\(turn)"
            let toolResUUID = "tr-\(turn)"
            let replyUUID = "as-\(turn)"
            let durUUID = "td-\(turn)"
            let callID = "toolu_\(turn)"
            let msgID = "msg_\(turn)"
            let parentJSON = prevUUID.map { "\"\($0)\"" } ?? "null"

            appendJSON(
                #"{"type":"user","uuid":"\#(userUUID)","parentUuid":\#(parentJSON),"timestamp":"\#(tsBase).000Z","message":{"role":"user","content":"Turn \#(turn): inspect module \#(turn) and check tests"}}"#
            )
            appendJSON(
                #"{"type":"assistant","uuid":"\#(thinkUUID)","parentUuid":"\#(userUUID)","timestamp":"\#(tsBase).100Z","message":{"id":"\#(msgID)","role":"assistant","model":"claude-opus-4-6","content":[{"type":"thinking","thinking":"Inspecting module \#(turn) state before running command."}]}}"#
            )
            appendJSON(
                #"{"type":"assistant","uuid":"\#(toolUseUUID)","parentUuid":"\#(thinkUUID)","timestamp":"\#(tsBase).200Z","message":{"id":"\#(msgID)","role":"assistant","model":"claude-opus-4-6","content":[{"type":"tool_use","id":"\#(callID)","name":"Bash","input":{"command":"swift test --filter Module\#(turn)","description":"Run module \#(turn) tests"}}]}}"#
            )
            appendJSON(
                #"{"type":"user","uuid":"\#(toolResUUID)","parentUuid":"\#(toolUseUUID)","timestamp":"\#(tsBase).500Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(callID)","content":"Test Suite Module\#(turn) passed (12 tests, 0 failures)."}]}}"#
            )
            appendJSON(
                #"{"type":"assistant","uuid":"\#(replyUUID)","parentUuid":"\#(toolResUUID)","timestamp":"\#(tsBase).800Z","message":{"id":"msg_reply_\(turn)","role":"assistant","model":"claude-opus-4-6","content":[{"type":"text","text":"Module \#(turn) tests passed cleanly with zero regressions."}]}}"#
            )
            appendJSON(
                #"{"type":"system","subtype":"turn_duration","uuid":"\#(durUUID)","parentUuid":"\#(replyUUID)","timestamp":"\#(tsBase).900Z","durationMs":900}"#
            )
            prevUUID = durUUID
        }
        return lines
    }

    @Test func claudeStreaming200PollsOn2000Records() {
        // 334 turns * 6 records = 2,004 initial records, then 200 streaming 1-record polls.
        let allLines = Self.makeClaudeSessionLines(turns: 370) // 2,220 records
        let initialCount = 2_000
        let pollCount = 200
        let context = ChatProjectionContext(activity: .working)

        var reducer = ClaudeTranscriptReducer(role: .main)
        reducer.append(Array(allLines[0..<initialCount]))
        let warmed = reducer.transcript(context)
        #expect(warmed.entries.count > 1_000)

        let start = ContinuousClock.now
        var lastTranscript = warmed
        for i in 0..<pollCount {
            reducer.append([allLines[initialCount + i]])
            lastTranscript = reducer.transcript(context)
        }
        let ms = Self.elapsedMs(start)
        print("TIMING ambition.claudeStreaming200PollsOn2000 ms=\(String(format: "%.1f", ms)) entries=\(lastTranscript.entries.count)")
        #expect(lastTranscript.entries.count > warmed.entries.count)
        #expect(ms < 500.0, "Claude streaming regressed to O(N): \(ms) ms (was 8,490.7 ms before incremental checkpoint)")
    }

    // MARK: - 3. Codex Streaming Polls on 2,000-Line Paginated Rollout

    private static func makeCodexPaginatedLines(turns: Int) -> [ChatLine] {
        var builder = CodexRolloutBuilder()
        for turn in 0..<turns {
            let tid = "t-\(turn)"
            builder.turnStarted(tid)
            builder.userMessage(tid, id: "u-\(turn)", text: "Turn \(turn): run benchmark check on module \(turn)")
            builder.item(tid, ["type": "Reasoning", "id": .string("r-\(turn)"), "summary_text": [.string("Checking module \(turn) state.")]])
            builder.command(tid, id: "cmd-\(turn)", argv: ["/bin/sh", "-c", "echo ok-\(turn)"], exitCode: 0, output: "ok-\(turn)\n")
            builder.agentMessage(tid, id: "a-\(turn)", text: "Module \(turn) completed cleanly.")
            builder.turnComplete(tid)
        }
        return builder.chatLines
    }

    @Test func codexStreaming200PollsOn2000Lines() {
        // 370 turns * 6 lines = 2,221 lines (incl session_meta)
        let allLines = Self.makeCodexPaginatedLines(turns: 370)
        let initialCount = 2_000
        let pollCount = 200
        let context = ChatProjectionContext(activity: .working)

        var reducer = CodexRolloutReducer(rolloutID: "codex-ambition")
        reducer.append(Array(allLines[0..<initialCount]))
        let warmed = reducer.transcript(context)
        #expect(warmed.entries.count > 1_000)

        let start = ContinuousClock.now
        var lastTranscript = warmed
        for i in 0..<pollCount {
            reducer.append([allLines[initialCount + i]])
            lastTranscript = reducer.transcript(context)
        }
        let ms = Self.elapsedMs(start)
        print("TIMING ambition.codexStreaming200PollsOn2000 ms=\(String(format: "%.1f", ms)) entries=\(lastTranscript.entries.count)")
        #expect(lastTranscript.entries.count > warmed.entries.count)
        #expect(ms < 250.0, "Codex streaming regressed to O(N): \(ms) ms (was 2,188.1 ms before incremental builder/projector)")
    }

    // MARK: - 4. Projected JSON Double-Tax (Agy & Claude 300-Row Scrollback Ingestion)

    @Test func projectedRowDoubleTaxAgyAndClaude3000Rows() async throws {
        // 10 pages x 300 rows = 3,000 projected rows each for Agy and Claude
        let pageSize = 300
        let pages = 10
        let agyPath = "/home/dev/.gemini/antigravity-cli/brain/ambition-agy/.system_generated/logs/transcript_full.jsonl"
        let claudePath = "/home/dev/.claude/projects/-home-dev-proj/ambition-claude.jsonl"

        func makeRowsJSON(program: ChatProgram, startSeq: Int, count: Int) -> Data {
            var rows: [String] = []
            rows.reserveCapacity(count)
            for i in 0..<count {
                let seq = startSeq + i
                let off = UInt64(seq * 512)
                switch (program, i % 3) {
                case (.agy, 0):
                    rows.append(
                        #"{"seq":\#(seq),"byteOff":\#(off),"byteLen":240,"type":"USER_INPUT","role":"user","ts":"2026-12-08T12:00:00Z","text":"Prompt \#(seq): inspect files and run build"}"#
                    )
                case (.agy, 1):
                    rows.append(
                        #"{"seq":\#(seq),"byteOff":\#(off),"byteLen":360,"type":"PLANNER_RESPONSE","role":"assistant","ts":"2026-12-08T12:00:01Z","text":"Checking build target \#(seq)","tools":[{"name":"run_command","summary":"swift test --filter Suite\#(seq)"},{"name":"read_file","summary":"/home/dev/proj/Sources/File\#(seq).swift"}]}"#
                    )
                case (.agy, _):
                    rows.append(
                        #"{"seq":\#(seq),"byteOff":\#(off),"byteLen":200,"type":"GENERIC","role":"tool","ts":"2026-12-08T12:00:02Z","text":"Completed step \#(seq) cleanly."}"#
                    )
                case (_, 0):
                    rows.append(
                        #"{"seq":\#(seq),"byteOff":\#(off),"byteLen":240,"type":"user","role":"user","ts":"2026-12-08T12:00:00Z","text":"Prompt \#(seq): inspect files and run build"}"#
                    )
                case (_, 1):
                    rows.append(
                        #"{"seq":\#(seq),"byteOff":\#(off),"byteLen":360,"type":"assistant","role":"assistant","ts":"2026-12-08T12:00:01Z","text":"Checking build target \#(seq)","tools":[{"name":"Bash","summary":"swift test --filter Suite\#(seq)"},{"name":"Read","summary":"/home/dev/proj/Sources/File\#(seq).swift"}]}"#
                    )
                default:
                    rows.append(
                        #"{"seq":\#(seq),"byteOff":\#(off),"byteLen":200,"type":"user","role":"user","ts":"2026-12-08T12:00:02Z","tools":[{"name":"tool_result","summary":"Completed step \#(seq) cleanly."}]}"#
                    )
                }
            }
            let totalRows = startSeq + count
            let path = program == .agy ? agyPath : claudePath
            return Data(
                """
                {
                  "path": "\(path)",
                  "fileSize": \(totalRows * 512),
                  "totalRows": \(totalRows),
                  "nextSeq": \(totalRows),
                  "hasMore": false,
                  "rows": [\(rows.joined(separator: ","))]
                }
                """.utf8
            )
        }

        let agyTailBody = makeRowsJSON(program: .agy, startSeq: 0, count: pageSize)
        let claudeTailBody = makeRowsJSON(program: .claude, startSeq: 0, count: pageSize)
        let files = ChatHostFiles(
            status: { _ in nil },
            list: { _ in nil },
            read: { _ in throw TransportError.hostFileUnreadable(status: 2) },
            home: { "/home/dev" }
        )

        let agyClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9101}"#.utf8))
                case "/v1/tail":
                    return .init(statusCode: 200, body: agyTailBody)
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        let claudeClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9102}"#.utf8))
                case "/v1/tail":
                    return .init(statusCode: 200, body: claudeTailBody)
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        let agyStart = ContinuousClock.now
        var agyEntryTotal = 0
        var agySawPredecoded = false
        for _ in 0..<pages {
            var source = ProjectedTranscriptSource(
                program: .agy, sessionID: "ambition-agy", explicitPath: agyPath, client: agyClient, tailLimit: pageSize
            )
            let lines = try #require(try await source.open(files))
            if lines.first?.predecoded != nil { agySawPredecoded = true }
            var reducer = AgyTranscriptReducer()
            reducer.append(lines)
            agyEntryTotal += reducer.transcript(ChatProjectionContext(activity: .idle)).entries.count
        }
        let agyMs = Self.elapsedMs(agyStart)

        let claudeStart = ContinuousClock.now
        var claudeEntryTotal = 0
        var claudeSawPredecoded = false
        for _ in 0..<pages {
            var source = ProjectedTranscriptSource(
                program: .claude, sessionID: "ambition-claude", explicitPath: claudePath, client: claudeClient,
                tailLimit: pageSize
            )
            let lines = try #require(try await source.open(files))
            if lines.first?.predecoded != nil { claudeSawPredecoded = true }
            var reducer = ClaudeTranscriptReducer(role: .main)
            reducer.append(lines)
            claudeEntryTotal += reducer.transcript(ChatProjectionContext(activity: .idle)).entries.count
        }
        let claudeMs = Self.elapsedMs(claudeStart)

        print(
            "TIMING ambition.projectedDoubleTax3000 agyMs=\(String(format: "%.1f", agyMs)) agyEntries=\(agyEntryTotal) claudeMs=\(String(format: "%.1f", claudeMs)) claudeEntries=\(claudeEntryTotal)"
        )
        #expect(agySawPredecoded)
        #expect(claudeSawPredecoded)
        #expect(agyEntryTotal == 4_990)
        #expect(claudeEntryTotal == 4_000)
        #expect(agyMs < 150.0, "Agy projected ingestion regressed: \(agyMs) ms")
        #expect(claudeMs < 250.0, "Claude projected ingestion regressed: \(claudeMs) ms")
    }

    // MARK: - 5. Differential Equivalence (Incremental == Fresh)

    @Test func claudeIncrementalEqualsFreshAcrossStreamingAndEdgeCases() {
        let allLines = Self.makeClaudeSessionLines(turns: 40)
        var incremental = ClaudeTranscriptReducer(role: .main)
        let working = ChatProjectionContext(activity: .working)
        let idle = ChatProjectionContext(activity: .idle)

        incremental.append(Array(allLines[0..<120]))
        let initialFresh = {
            var r = ClaudeTranscriptReducer(role: .main)
            r.append(Array(allLines[0..<120]))
            return r.transcript(working)
        }()
        #expect(incremental.transcript(working) == initialFresh)

        // Step record-by-record across user prompts, thinking, tool_use, tool_result, text, turn_duration
        for idx in 120..<allLines.count {
            incremental.append([allLines[idx]])
            let got = incremental.transcript(working)
            var fresh = ClaudeTranscriptReducer(role: .main)
            fresh.append(Array(allLines[0...idx]))
            let expected = fresh.transcript(working)
            #expect(got == expected, "Claude incremental diverged at record \(idx)")
            #expect(incremental.chain(working) == fresh.chain(working), "Claude chain diverged at record \(idx)")
        }

        // Activity flip must still match fresh
        var freshIdle = ClaudeTranscriptReducer(role: .main)
        freshIdle.append(allLines)
        #expect(incremental.transcript(idle) == freshIdle.transcript(idle))
    }

    @Test func codexIncrementalEqualsFreshAcrossStreamingAndEdgeCases() {
        let allLines = Self.makeCodexPaginatedLines(turns: 40)
        var incremental = CodexRolloutReducer(rolloutID: "codex-diff")
        let working = ChatProjectionContext(activity: .working)
        let blocked = ChatProjectionContext(activity: .blocked)

        incremental.append(Array(allLines[0..<120]))
        var initialFresh = CodexRolloutReducer(rolloutID: "codex-diff")
        initialFresh.append(Array(allLines[0..<120]))
        #expect(incremental.projection(working) == initialFresh.projection(working))

        for idx in 120..<allLines.count {
            incremental.append([allLines[idx]])
            let got = incremental.projection(working)
            var fresh = CodexRolloutReducer(rolloutID: "codex-diff")
            fresh.append(Array(allLines[0...idx]))
            let expected = fresh.projection(working)
            #expect(got == expected, "Codex incremental diverged at line \(idx)")
        }

        var freshBlocked = CodexRolloutReducer(rolloutID: "codex-diff")
        freshBlocked.append(allLines)
        #expect(incremental.projection(blocked) == freshBlocked.projection(blocked))
    }

    @Test func subscriptionUsageMenuShowsBoth5hAnd7dResetTimes() {
        let now = Date(timeIntervalSince1970: 1_791_500_000)
        let row = AgentHeaderUsageSummary.SubscriptionRow(
            id: "agy",
            title: "Antigravity",
            program: "agy",
            windows: [
                .init(id: "5h", shortLabel: "5h", usedPercent: 36, resetsAt: now.addingTimeInterval(5_400), isExpired: false),
                .init(id: "7d", shortLabel: "7d", usedPercent: 51, resetsAt: now.addingTimeInterval(5 * 86_400 + 18 * 3_600), isExpired: false),
            ],
            primaryUsedPercent: 51
        )
        let subtitle = row.subtitle(now: now, locale: Locale(identifier: "en_US_POSIX"))
        #expect(subtitle.contains("5h 36%"))
        #expect(subtitle.contains("1h"))
        #expect(subtitle.contains("7d 51%"))
        #expect(subtitle.contains("5d"))

        let singleRow = AgentHeaderUsageSummary.SubscriptionRow(
            id: "codex",
            title: "Codex",
            program: "codex",
            windows: [
                .init(id: "7d", shortLabel: "7d", usedPercent: 35, resetsAt: now.addingTimeInterval(5 * 86_400 + 18 * 3_600), isExpired: false),
            ],
            primaryUsedPercent: 35
        )
        let singleSubtitle = singleRow.subtitle(now: now, locale: Locale(identifier: "en_US_POSIX"))
        #expect(singleSubtitle.contains("7d 35%"))
        #expect(singleSubtitle.contains("resets in"))
        #expect(singleSubtitle.contains("5d"))
    }

    @Test func chatImagePreviewExposesShareAndSaveActionsAfterLoad() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
        let png = renderer.pngData { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let controller = ChatImagePreviewController(path: "/tmp/kevin-infographic.png") { _ in png }
        controller.loadViewIfNeeded()

        let leftItems = try #require(controller.navigationItem.leftBarButtonItems)
        #expect(leftItems.count == 2)
        #expect(leftItems[0].accessibilityIdentifier == "chat.image-preview.share")
        #expect(leftItems[1].accessibilityIdentifier == "chat.image-preview.save")
        #expect(ChatImagePreviewController.shareFileName(for: "/tmp/kevin-infographic.png") == "kevin-infographic.png")

        for _ in 0..<50 where !controller.isLoaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.isLoaded)
        #expect(controller.loadedData == png)
        #expect(leftItems[0].isEnabled)
        #expect(leftItems[1].isEnabled)
    }
}
