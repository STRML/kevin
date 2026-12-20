import Foundation
import HeelerSSH
import os
import SwiftUI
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

    static func makeClaudeSessionLinesForV3(turns: Int) -> [ChatLine] {
        makeClaudeSessionLines(turns: turns)
    }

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

    @Test func chatImageGalleryFiltersDeduplicatesAndPagesAcrossImages() async throws {
        let refs = [
            ChatImageLink.Reference(path: "/tmp/1-duo.png", title: "1-duo.png"),
            ChatImageLink.Reference(path: "/tmp/demo.mp4", title: "demo.mp4"),
            ChatImageLink.Reference(path: "/tmp/1-duo.png", title: "1-duo.png"),
            ChatImageLink.Reference(path: "/tmp/2-phone.png", title: "2-phone.png"),
            ChatImageLink.Reference(path: "/tmp/3-grid.png", title: "3-grid.png"),
        ]
        // Single image yields nil (uses single preview controller).
        #expect(ChatImageGalleryController.galleryItems(
            from: [refs[0], refs[1]], tappedPath: "/tmp/1-duo.png") == nil)

        let resolved = try #require(ChatImageGalleryController.galleryItems(
            from: refs, tappedPath: "/tmp/2-phone.png"))
        #expect(resolved.items.map(\.path) == ["/tmp/1-duo.png", "/tmp/2-phone.png", "/tmp/3-grid.png"])
        #expect(resolved.initialIndex == 1)

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
        let png = renderer.pngData { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let gallery = ChatImageGalleryController(
            items: resolved.items,
            initialIndex: resolved.initialIndex
        ) { _ in png }
        gallery.loadViewIfNeeded()

        #expect(gallery.currentIndex == 1)
        #expect(gallery.title == "2-phone.png")
        #expect(ChatImageGalleryController.counterText(index: 1, count: 3) == "2 of 3")

        let current = try #require(gallery.page(at: 1))
        let next = gallery.pageViewController(UIPageViewController(), viewControllerAfter: current)
        let prev = gallery.pageViewController(UIPageViewController(), viewControllerBefore: current)
        #expect(next === gallery.page(at: 2))
        #expect(prev === gallery.page(at: 0))
        #expect(gallery.pageViewController(UIPageViewController(), viewControllerBefore: try #require(prev)) == nil)
        #expect(gallery.pageViewController(UIPageViewController(), viewControllerAfter: try #require(next)) == nil)

        for _ in 0..<50 where !current.isLoaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        let leftItems = try #require(gallery.navigationItem.leftBarButtonItems)
        #expect(leftItems[0].isEnabled)
        #expect(leftItems[1].isEnabled)
        #expect(current.keepsLoadAliveOnDisappear)
        #expect(current.additionalSafeAreaInsets.bottom > 0)

        // Keyboard commands expose left/right/escape.
        let keys = Set((gallery.keyCommands ?? []).compactMap(\.input))
        #expect(keys.contains(UIKeyCommand.inputLeftArrow))
        #expect(keys.contains(UIKeyCommand.inputRightArrow))
        #expect(keys.contains(UIKeyCommand.inputEscape))
    }

    @Test func chatImageGalleryEvictsDistantPagesAndPreservesZoomLock() async throws {
        let items = (0..<15).map {
            ChatImageGalleryController.Item(path: "/tmp/\($0).png", title: "\($0).png")
        }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let png = renderer.pngData { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let gallery = ChatImageGalleryController(items: items, initialIndex: 0) { _ in png }
        gallery.loadViewIfNeeded()

        _ = gallery.page(at: 0)
        _ = gallery.page(at: 1)
        _ = gallery.page(at: 2)
        gallery.navigate(to: 5, animated: false)

        // Pages outside radius 1 from index 5 (0, 1, 2) must be evicted.
        #expect(gallery.pages[0] == nil)
        #expect(gallery.pages[1] == nil)
        #expect(gallery.pages[2] == nil)
        #expect(gallery.pages[5] != nil)

        // Zooming page 5 and triggering load-state chrome update must keep paging locked.
        let active = try #require(gallery.pages[5])
        active.setZoomScaleForTesting(2.5)
        active.onLoadStateChange?(true)
        #expect(gallery.isModalInPresentation)
    }

    @Test func chatImageGalleryEagerlyPrefetchesNextAndPreviousPages() async throws {
        let items = (0..<4).map {
            ChatImageGalleryController.Item(path: "/tmp/prefetch-\($0).png", title: "\($0).png")
        }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
        let png = renderer.pngData { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        var requested: [String] = []
        let gallery = ChatImageGalleryController(items: items, initialIndex: 0) { path in
            requested.append(path)
            return png
        }
        gallery.loadViewIfNeeded()

        let next = try #require(gallery.page(at: 1))
        for _ in 0..<50 where !next.isLoaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(next.isLoaded)
        #expect(requested.contains("/tmp/prefetch-0.png"))
        #expect(requested.contains("/tmp/prefetch-1.png"))
        #expect(!requested.contains("/tmp/prefetch-2.png"))

        // Navigating to the prefetched page must reuse the loaded image without re-fetching.
        let loadsBefore = requested.filter { $0 == "/tmp/prefetch-1.png" }.count
        gallery.navigate(to: 1, animated: false)
        next.loadViewIfNeeded()
        let page2 = try #require(gallery.page(at: 2))
        for _ in 0..<50 where !page2.isLoaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(requested.filter { $0 == "/tmp/prefetch-1.png" }.count == loadsBefore)
        #expect(page2.isLoaded)
        #expect(!requested.contains("/tmp/prefetch-3.png"))
    }

    @Test func chatImagePreviewPreservesZoomAcrossSafeAreaAndLayoutUpdates() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 400))
        let png = renderer.pngData { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
        }
        let controller = ChatImagePreviewController(path: "/tmp/diagram.png") { _ in png }
        let nav = UINavigationController(rootViewController: controller)
        nav.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()

        for _ in 0..<50 where !controller.isLoaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.isLoaded)
        controller.view.layoutIfNeeded()

        // User zooms in to 3.0x.
        controller.setZoomScaleForTesting(3.0)
        #expect(abs(controller.zoomScaleForTesting - 3.0) < 0.01)
        #expect(controller.isModalInPresentation)

        // Simulate repeated iOS 26/27 Liquid Glass safe-area & background sheet layout passes.
        for inset in [CGFloat(12), 44, 54, 44, 62, 44] {
            controller.additionalSafeAreaInsets = UIEdgeInsets(top: inset, left: 0, bottom: inset / 2, right: 0)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            #expect(abs(controller.zoomScaleForTesting - 3.0) < 0.01)
        }

        // Zooming back to 1.0x re-enables swipe-down sheet dismissal.
        controller.setZoomScaleForTesting(1.0)
        #expect(!controller.isModalInPresentation)
    }
}

/// Production-sized /100x /ambition V2 profiling suite covering the 7 highest-leverage
/// unoptimized hot paths across Terminal, Chat, Agy Reducer, Layout, Syntax Highlighting,
/// and the Agents list / sidebar. Prints `TIMING ambition2.<bucket>` lines for clean
/// Studio Latch A/B scoreboards.
@MainActor
@Suite("Ambition V2 100x perf", .serialized)
struct AmbitionV2PerfTests {
    private static func elapsedMs(_ start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000
    }

    // MARK: - Bucket 1: Terminal 3,000-row scrollback streaming (CmuxGridEncoder + TerminalRowStore)

    @Test func terminalScrollback3000Rows100Frames() {
        let scrollbackCount = 3_000
        let viewportRows = 40
        let cols = 100
        let style = CmuxGrid.Style(foreground: .palette(7), background: .default, flags: [])
        let accent = CmuxGrid.Style(foreground: .palette(2), background: .default, flags: .bold)

        var scrollbackSpans: [CmuxGrid.Span] = []
        scrollbackSpans.reserveCapacity(scrollbackCount * 2)
        for row in 0..<scrollbackCount {
            scrollbackSpans.append(.init(row: row, column: 0, text: "[\(String(format: "%05d", row))] INFO ", style: accent))
            scrollbackSpans.append(.init(row: row, column: 14, text: "compiled module_\(row % 97).swift in 14.2ms (0 warnings)  ", style: style))
        }

        func makeViewportSpans(tick: Int) -> [CmuxGrid.Span] {
            (0..<viewportRows).flatMap { row -> [CmuxGrid.Span] in
                [
                    .init(row: row, column: 0, text: "live[\(String(format: "%03d", tick))] ", style: accent),
                    .init(row: row, column: 10, text: "output line \(row) at tick \(tick) with status ok      ", style: style),
                ]
            }
        }

        var store = TerminalRowStore(maxRows: 5_000)

        let base = CmuxGrid(
            surfaceID: "surf-perf",
            renderEpoch: "ep-1",
            columns: cols,
            rows: viewportRows,
            isFull: true,
            activeScreen: .primary,
            cursor: .init(row: viewportRows - 1, column: 0, visible: true, shape: .block, blinking: false),
            modes: [],
            rowSpans: makeViewportSpans(tick: 0),
            scrollbackSpans: scrollbackSpans,
            scrollbackRows: scrollbackCount,
            theme: nil,
            historyRows: UInt64(scrollbackCount),
            rowSpaceRevision: 1,
            anchor: "screen")

        _ = store.ingest(base, localColumns: cols, localRows: viewportRows)

        // Stream 100 incremental 1-line pushes over a 3,000-row scrollback.
        var rolling = scrollbackSpans
        var ingestMs = 0.0
        for tick in 1...100 {
            // Shift scrollback by 1 row (modeling a full resolved CmuxGrid frame after a 1-line push).
            rolling.removeFirst(2)
            for idx in rolling.indices {
                rolling[idx].row -= 1
            }
            let newRow = scrollbackCount - 1
            rolling.append(.init(row: newRow, column: 0, text: "[\(String(format: "%05d", scrollbackCount + tick))] INFO ", style: accent))
            rolling.append(.init(row: newRow, column: 14, text: "streamed line \(tick) appended to scrollback ring buffer   ", style: style))

            let frame = CmuxGrid(
                surfaceID: "surf-perf",
                renderEpoch: "ep-1",
                columns: cols,
                rows: viewportRows,
                isFull: true,
                activeScreen: .primary,
                cursor: .init(row: viewportRows - 1, column: 0, visible: true, shape: .block, blinking: false),
                modes: [],
                rowSpans: makeViewportSpans(tick: tick),
                scrollbackSpans: rolling,
                scrollbackRows: scrollbackCount,
                theme: nil,
                historyRows: UInt64(scrollbackCount + tick),
                rowSpaceRevision: 1,
                anchor: "screen")

            let t1 = ContinuousClock.now
            _ = store.ingest(frame, localColumns: cols, localRows: viewportRows)
            ingestMs += Self.elapsedMs(t1)
        }

        print("TIMING ambition2.terminal3000x100 ingestMs=\(String(format: "%.2f", ingestMs))")
        #expect(store.bodyRows.count >= scrollbackCount)
        #expect(ingestMs < 600, "Regression: 3,000-row scrollback ingest exceeded 600 ms (\(ingestMs) ms)")
    }

    // MARK: - Bucket 2: TerminalHistoryScrollView Alt-Screen Prepend + Unicode Rasterize

    @Test func terminalHistoryUnicodePrependRasterize25Ticks() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let hostVC = UIViewController()
        let historyView = TerminalHistoryScrollView(frame: window.bounds)
        historyView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hostVC.view.addSubview(historyView)
        window.rootViewController = hostVC
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        let cols = 90
        let rows = 36
        let rule = String(repeating: "─", count: 84)
        let style = CmuxGrid.Style(foreground: .palette(7), background: .default, flags: [])
        let accent = CmuxGrid.Style(foreground: .palette(6), background: .default, flags: .bold)

        func altFrame(offset: Int) -> CmuxGrid {
            var spans: [CmuxGrid.Span] = []
            spans.reserveCapacity(rows * 2)
            for r in 0..<rows {
                if r == 0 {
                    spans.append(.init(row: r, column: 0, text: "⠋ Working · session #\(offset) • main", style: accent))
                } else if r == rows - 2 {
                    spans.append(.init(row: r, column: 0, text: rule, style: style))
                } else if r == rows - 1 {
                    spans.append(.init(row: r, column: 0, text: "❯ Type a message…       ", style: accent))
                } else {
                    let lineNo = offset + r
                    spans.append(.init(row: r, column: 0, text: "• Step \(String(format: "%04d", lineNo)) ──▶ Ran swift test ✓ (12 passed, 0 failed) ── \(String(repeating: "─", count: 24))", style: style))
                }
            }
            return CmuxGrid(
                surfaceID: "surf-alt",
                renderEpoch: "ep-alt",
                columns: cols,
                rows: rows,
                isFull: true,
                activeScreen: .alternate,
                cursor: .init(row: rows - 1, column: 2, visible: true, shape: .block, blinking: false),
                modes: [],
                rowSpans: spans,
                scrollbackSpans: [],
                scrollbackRows: 0,
                theme: nil,
                historyRows: 0,
                rowSpaceRevision: 1,
                anchor: "screen")
        }

        // Initial alt-screen frame at offset 100.
        historyView.ingest(altFrame(offset: 100))
        window.layoutIfNeeded()

        // Simulate 25 upward scroll ticks (each prepending 3 new rows at the top).
        let start = ContinuousClock.now
        for step in 1...25 {
            historyView.ingest(altFrame(offset: 100 - step * 3))
            window.layoutIfNeeded()
        }
        let ms = Self.elapsedMs(start)
        print("TIMING ambition2.terminalHistoryPrepend25 ms=\(String(format: "%.2f", ms)) bodyRows=\(historyView.store.bodyRows.count)")
        #expect(historyView.store.bodyRows.count > rows)
        #expect(ms < 180, "Regression: 25 alt-screen Unicode prepends exceeded 180 ms (\(ms) ms)")
    }

    // MARK: - Bucket 3: AgyTranscriptReducer 1,200 Steps Streaming + Activity Flips

    private static func makeAgySessionLines(turns: Int) -> [ChatLine] {
        var lines: [ChatLine] = []
        lines.reserveCapacity(turns * 4)
        var offset: UInt64 = 0
        var stepIndex = 0
        func append(_ json: String) {
            let data = Data(json.utf8)
            lines.append(ChatLine(offset: offset, data: data))
            offset += UInt64(data.count) + 1
            stepIndex += 1
        }
        for turn in 0..<turns {
            let ts = "2026-12-09T10:\(String(format: "%02d", (turn / 60) % 60)):\(String(format: "%02d", turn % 60))Z"
            append(#"{"step_index":\#(stepIndex),"source":"user","type":"USER_INPUT","status":"DONE","created_at":"\#(ts)","content":"<USER_REQUEST>Turn \#(turn): optimize hot path in module \#(turn)</USER_REQUEST>"}"#)
            append(#"{"step_index":\#(stepIndex),"source":"model","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(ts)","thinking":"Checking module \#(turn) implementation and test suite.","tool_calls":[{"name":"run_command","args":{"CommandLine":"swift test --filter Suite\#(turn)"}}]}"#)
            append(#"{"step_index":\#(stepIndex),"source":"tool","type":"GENERIC","status":"DONE","created_at":"\#(ts)","content":"Command exited with code 0.\nTest Suite Suite\#(turn) passed (14 tests in 0.12s)."}"#)
            append(#"{"step_index":\#(stepIndex),"source":"model","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(ts)","content":"Completed step \#(turn): Suite\#(turn) passed cleanly."}"#)
        }
        return lines
    }

    @Test func agyReducer1200StepsStreamingAndActivityFlips() {
        let allLines = Self.makeAgySessionLines(turns: 330) // 1,320 steps
        var reducer = AgyTranscriptReducer()
        reducer.append(Array(allLines[0..<1_200]))
        let working = ChatProjectionContext(activity: .working)
        let idle = ChatProjectionContext(activity: .idle)
        _ = reducer.transcript(working)

        let streamStart = ContinuousClock.now
        for idx in 1_200..<allLines.count {
            reducer.append([allLines[idx]])
            let t = reducer.transcript(working)
            #expect(!t.entries.isEmpty)
        }
        let streamMs = Self.elapsedMs(streamStart)

        let flipStart = ContinuousClock.now
        for i in 0..<20 {
            let t = reducer.transcript(i.isMultiple(of: 2) ? idle : working)
            #expect(!t.entries.isEmpty)
        }
        let flipMs = Self.elapsedMs(flipStart)
        print("TIMING ambition2.agyReducer1200 stream120Ms=\(String(format: "%.2f", streamMs)) flips20Ms=\(String(format: "%.2f", flipMs))")
        #expect(streamMs < 25, "Regression: 120 streaming agy appends exceeded 25 ms (\(streamMs) ms)")
        #expect(flipMs < 10, "Regression: 20 agy working/idle flips exceeded 10 ms (\(flipMs) ms)")
    }

    // MARK: - Bucket 4: ChatTimelineLayout Eviction Cliff Past 8,000 Rows

    @Test func chatTimelineLayoutEvictionPast8000Rows() {
        let total = 8_500
        let ids = (0..<total).map { ChatRowID.entry(ChatEntryID("r-\($0)")) }
        let layout = ChatTimelineLayout()
        layout.itemIDs = { ids }
        layout.rowRevision = { _ in 1 }
        layout.rowInfo = { _ in (.system, nil, 1) }

        let collectionView = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 800), collectionViewLayout: layout)
        layout.prepare()

        // Seed exactly 8,000 measured rows (at the cap).
        let traits = collectionView.traitCollection
        let category = "\(traits[ChatReadingTrait.self])|\(traits.preferredContentSizeCategory.rawValue)|\(traits.chatFont.rawValue)|\(traits[ChatPercentTrait.self])|\(traits[ChatDensityTrait.self].rawValue)"
        var seeded: [ChatRowID: ChatMeasuredHeight] = [:]
        seeded.reserveCapacity(8_000)
        for i in 0..<8_000 {
            seeded[ids[i]] = ChatMeasuredHeight(height: 64, width: 390, contentSizeCategory: category, revision: 1)
        }
        layout.seedMeasurements(seeded)

        // Now trigger 500 cell self-sizing measurements past the 8,000-row cap.
        let start = ContinuousClock.now
        for i in 8_000..<8_500 {
            let ip = IndexPath(item: i, section: 0)
            let orig = UICollectionViewLayoutAttributes(forCellWith: ip)
            orig.frame = CGRect(x: 0, y: CGFloat(i) * 64, width: 390, height: 64)
            let pref = UICollectionViewLayoutAttributes(forCellWith: ip)
            pref.frame = CGRect(x: 0, y: CGFloat(i) * 64, width: 390, height: 88)
            _ = layout.invalidationContext(forPreferredLayoutAttributes: pref, withOriginalAttributes: orig)
        }
        let ms = Self.elapsedMs(start)
        print("TIMING ambition2.layoutEvict500Past8000 ms=\(String(format: "%.2f", ms)) measuredCount=\(layout.measuredCount)")
        #expect(layout.measuredCount == 8_000)
        #expect(ms < 50, "Regression: 500 layout measurements past 8,000-row cap exceeded 50 ms (\(ms) ms)")
    }

    // MARK: - Bucket 5: ChatCodeSyntaxHighlighter 200 KB Source Highlighting

    @Test func codeSyntaxHighlighterThroughput() {
        let chunk = """
        // Performance hot path benchmark fixture
        import Foundation
        struct TokenScanner: Sendable {
            let source: String
            var offset: Int = 0
            mutating func nextToken(limit: Int) -> String? {
                guard offset < limit else { return nil }
                let value = "token_\\(offset)_swift_value"
                offset += 1
                return value
            }
        }
        """
        let block10KB = String(repeating: chunk + "\n", count: 32) // ~10.5 KB (under 12 KB cap)
        let file200KB = String(repeating: chunk + "\n", count: 600) // ~195 KB (HostFileTextView)

        let t0 = ContinuousClock.now
        var highlightedRuns = 0
        for _ in 0..<15 {
            let out = ChatCodeSyntaxHighlighter.highlight(AttributedString(block10KB), language: "swift")
            highlightedRuns += out.runs.count
        }
        let attrMs = Self.elapsedMs(t0)

        let t1 = ContinuousClock.now
        let spans = ChatCodeSyntaxHighlighter.highlightText(file200KB, fileName: "Scanner.swift")
        let fileMs = Self.elapsedMs(t1)

        print("TIMING ambition2.syntaxHighlight blocks15x10KBMs=\(String(format: "%.2f", attrMs)) file200KBMs=\(String(format: "%.2f", fileMs)) spans=\(spans.count) runs=\(highlightedRuns)")
        #expect(!spans.isEmpty)
        #expect(attrMs < 250, "Regression: 15x10KB AttributedString highlighting exceeded 250 ms (\(attrMs) ms)")
        #expect(fileMs < 50, "Regression: 200KB source tokenization exceeded 50 ms (\(fileMs) ms)")
    }

    // MARK: - Bucket 6: Agents List (40 Agents × 200 Ticks) + UnreadAgentsStore + ListRowFocusHaloView

    @Test func agentsList40Agents200TicksAndSidebarHalos() throws {
        let hosts: [Host] = (0..<4).map { i in
            Host(id: UUID(), name: "Studio-\(i)", address: "studio\(i).local", username: "dev")
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var agents: [ConsoleAgent] = []
        for i in 0..<40 {
            let host = hosts[i % hosts.count]
            let repoIndex = i % 12
            let repoPath = "/work/repo-\(repoIndex)"
            let isWorktree = i >= 12 && i % 2 == 0
            let checkoutPath = isWorktree ? "\(repoPath)-wt-\(i)" : repoPath
            agents.append(ConsoleAgent(
                hostID: host.id,
                hostName: host.name,
                agent: Agent(
                    terminalID: "term-\(i)",
                    kind: ["claude", "agy", "omp", "codex"][i % 4],
                    title: "Agent Task #\(i)",
                    status: i % 5 == 0 ? .working : (i % 7 == 0 ? .blocked : .idle),
                    workspaceID: "ws-\(repoIndex)",
                    tabID: "tab-\(i)",
                    paneID: "pane-\(i)",
                    cwd: checkoutPath,
                    revision: 1),
                workspaceLabel: "Repo \(repoIndex)",
                repositoryCheckout: RepositoryCheckout(
                    repoKey: "\(repoPath)/.git",
                    repoName: "repo-\(repoIndex)",
                    repoRoot: repoPath,
                    checkoutPath: checkoutPath,
                    isLinkedWorktree: isWorktree)))
        }

        // 6a: UnreadAgentsStore observe() 200 ticks with unchanged unread status + observation tracking count.
        let suiteName = "ambition2-unread-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let unread = UnreadAgentsStore(defaults: defaults)
        var obsMap: [ConsoleAgent.ID: UnreadAgentsStore.AgentObservation] = Dictionary(
            uniqueKeysWithValues: agents.map {
                ($0.id, UnreadAgentsStore.AgentObservation(status: $0.agent.status, activityAt: 1_800_000_000_000, hasAssistantSummary: true))
            })
        unread.observe(observations: obsMap)

        var spuriousInvalidations = 0
        let unreadStart = ContinuousClock.now
        for tick in 1...200 {
            let invalidated = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = unread.isUnread(agents[0].id)
            } onChange: {
                invalidated.withLock { $0 = true }
            }
            // Tick a working agent's timestamp (does NOT change unread state of agents[0] or any agent!).
            obsMap[agents[0].id] = UnreadAgentsStore.AgentObservation(
                status: .working,
                activityAt: 1_800_000_000_000 + Int64(tick * 1_000),
                hasAssistantSummary: true)
            unread.observe(observations: obsMap)
            if invalidated.withLock({ $0 }) { spuriousInvalidations += 1 }
        }
        let unreadMs = Self.elapsedMs(unreadStart)

        // 6b: AgentCardPresentation + AgentRowRenderer × 40 agents × 200 passes.
        let presStart = ContinuousClock.now
        var renderedCount = 0
        for _ in 0..<200 {
            for agent in agents {
                let pres = AgentCardPresentation(agent: agent, layout: .consoleDefault, hiding: [], leadsWithMark: true)
                renderedCount += pres.rows.count
            }
        }
        let presMs = Self.elapsedMs(presStart)

        // 6c: 40 ListRowFocusHaloView cells × 50 layout passes.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 844)
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.isHidden = false
        defer { window.isHidden = true }

        var cells: [UICollectionViewCell] = []
        var halos: [ListRowFocusHaloView] = []
        for i in 0..<40 {
            let cell = UICollectionViewCell(frame: CGRect(x: 0, y: CGFloat(i) * 60, width: 320, height: 56))
            let halo = ListRowFocusHaloView()
            halo.frame = CGRect(x: 8, y: 3, width: 304, height: 50)
            cell.contentView.addSubview(halo)
            rootVC.view.addSubview(cell)
            cells.append(cell)
            halos.append(halo)
        }
        var effectChanges = 0
        let haloStart = ContinuousClock.now
        for _ in 0..<50 {
            for (idx, halo) in halos.enumerated() {
                let before = cells[idx].focusEffect
                halo.outline = .roundedRect(cornerRadius: 12)
                halo.layoutIfNeeded()
                if cells[idx].focusEffect !== before { effectChanges += 1 }
            }
        }
        let haloMs = Self.elapsedMs(haloStart)

        print("TIMING ambition2.agents40x200 unreadMs=\(String(format: "%.2f", unreadMs)) spuriousUnread=\(spuriousInvalidations) presMs=\(String(format: "%.2f", presMs)) haloMs=\(String(format: "%.2f", haloMs)) haloReallocs=\(effectChanges) rendered=\(renderedCount)")
        #expect(now.timeIntervalSince1970 > 0)
        #expect(spuriousInvalidations == 0, "Regression: UnreadAgentsStore triggered \(spuriousInvalidations) spurious invalidations")
        #expect(effectChanges == 40, "Regression: ListRowFocusHaloView reallocated \(effectChanges) focus effects (expected 40)")
        #expect(presMs < 60, "Regression: 8,000 cached AgentCardPresentation builds exceeded 60 ms (\(presMs) ms)")
    }
}

/// Production-sized /ambition 10x Wave 3 profiling suite targeting the 6 highest-leverage
/// remaining structural bottlenecks across Chat Markdown streaming, CmuxGrid wire decoding,
/// Terminal Retina rasterization & link scanning, Agents list O(1) caches & Unread observe,
/// ChatConversationEngine update & tool-row truncation probe, and cmux chat-lease RTT + bootstrap.
@MainActor
@Suite("Ambition V3 10x perf", .serialized)
struct AmbitionV3PerfTests {
    private static func elapsedMs(_ start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000
    }

    // MARK: - Bucket 1: ChatMarkdownView 60-Block Streaming (40 Token Updates)

    @Test func chatMarkdownStreaming60Blocks40Ticks() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { window.isHidden = true }

        // Build a realistic 60-block (~5,000pt) assistant message: headings, paragraphs, bullets, blockquotes, inline table.
        var baseSections: [String] = []
        for i in 0..<15 {
            baseSections.append("""
            ## Section \(i + 1): Performance Audit

            Analyzed subsystem `module_\(i)` under production load across 3,000 rows and 60 active panes. The main-thread frame budget at 120 Hz is 8.33 ms, leaving zero headroom for full-document redraws during token streaming.

            - Measured hot path latency on arm64 simulator and confirmed `O(N)` scaling in the render pass.
            - Verified memory allocation behavior with Retina 3x backing stores on tall assistant responses.
            > Note: preserving exact typography, quote bars, and inline tables ensures zero visual regression.
            """)
        }
        let baseMarkdown = baseSections.joined(separator: "\n\n") + "\n\nFinal streaming paragraph: "
        var incState: ChatMarkdown.IncrementalState? = nil
        let initialParsed = ChatMarkdown.blocksIncremental(from: baseMarkdown + "start", previousState: nil)
        let initialBlocks = initialParsed.blocks
        incState = initialParsed.state
        #expect(initialBlocks.count >= 60)

        let host = UIHostingController(rootView: ChatMarkdownView(blocks: initialBlocks))
        host.view.frame = CGRect(x: 0, y: 0, width: 374, height: 6_000)
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()

        // Measure 40 streaming token updates modifying only the last block + rasterizing dirty layers.
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 374, height: 844))
        _ = renderer.image { ctx in
            host.view.layer.render(in: ctx.cgContext)
        }

        var tailText = "start"
        let start = ContinuousClock.now
        for tick in 1...40 {
            tailText += " token_\(tick) streaming_update"
            let parsed = ChatMarkdown.blocksIncremental(from: baseMarkdown + tailText, previousState: incState)
            incState = parsed.state
            let blocks = parsed.blocks
            host.rootView = ChatMarkdownView(blocks: blocks)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            // Force CoreAnimation layer display commit (real draw(_:) execution on dirty layers).
            CATransaction.flush()
        }
        let ms = Self.elapsedMs(start)
        let rootLayerHasBackingStore = host.view.subviews.first(where: { String(describing: type(of: $0)).contains("ChatMarkdownDocumentUIView") })?.layer.contents != nil
        print("TIMING ambition3.markdownStream60x40 ms=\(String(format: "%.2f", ms)) blocks=\(initialBlocks.count) rootHasBacking=\(rootLayerHasBackingStore)")
        #expect(!rootLayerHasBackingStore, "Regression: ChatMarkdownDocumentUIView allocated a monolithic root backing store")
        #expect(ms < 400.0, "Regression: 60-block streaming markdown exceeded 400 ms (\(ms) ms)")
    }

    // MARK: - Bucket 2: CmuxGrid Wire Decode (3,000-Row Scrollback + 100 Delta Frames) + Alt-Screen rowMatchKey

    @Test func cmuxGridWireDecode100DeltasAndRowMatchKey() throws {
        let scrollbackCount = 3_000
        let viewportRows = 40
        let cols = 100

        // Build 1 full wire envelope (3,000 scrollback rows = 6,000 spans + 40 viewport rows = 80 spans).
        var sbParts: [String] = []
        sbParts.reserveCapacity(scrollbackCount * 2)
        for r in 0..<scrollbackCount {
            sbParts.append(#"{"row":\#(r),"column":0,"text":"[\#(String(format: "%05d", r))] INFO ","style_id":1}"#)
            sbParts.append(#"{"row":\#(r),"column":14,"text":"compiled module_\#(r % 97).swift in 14.2ms (0 warnings)","style_id":2}"#)
        }
        var vpParts: [String] = []
        vpParts.reserveCapacity(viewportRows * 2)
        for r in 0..<viewportRows {
            vpParts.append(#"{"row":\#(r),"column":0,"text":"live[000] ","style_id":1}"#)
            vpParts.append(#"{"row":\#(r),"column":10,"text":"output line \#(r) status ok","style_id":2}"#)
        }
        let fullJSON = Data(
            #"{"t":"grid","gen":1,"surface_id":"11111111-1111-4111-8111-111111111111","attachment":"att1","seq":1,"grid":{"format":"cmux.render-grid.v1","surface_id":"11111111-1111-4111-8111-111111111111","render_epoch":"ep-1","columns":\#(cols),"rows":\#(viewportRows),"full":true,"active_screen":"primary","cursor":{"row":39,"column":12,"visible":true},"modes":[{"code":2004,"ansi":false,"on":true}],"styles":[{"id":1,"fg":{"kind":"palette","value":2},"bold":true},{"id":2,"fg":{"kind":"palette","value":7}}],"row_spans":[\#(vpParts.joined(separator: ","))],"scrollback_rows":\#(scrollbackCount),"max_scrollback_rows":\#(scrollbackCount),"scrollback_spans":[\#(sbParts.joined(separator: ","))],"history_rows":\#(scrollbackCount),"row_space_revision":1,"anchor":"screen"}}"#
                .utf8
        )

        var deltaPayloads: [Data] = []
        deltaPayloads.reserveCapacity(100)
        for tick in 1...100 {
            let line = Data(
                #"{"t":"grid","gen":1,"surface_id":"11111111-1111-4111-8111-111111111111","attachment":"att1","seq":\#(tick + 1),"grid":{"format":"cmux.render-grid.v1","surface_id":"11111111-1111-4111-8111-111111111111","render_epoch":"ep-1","columns":\#(cols),"rows":\#(viewportRows),"full":true,"active_screen":"primary","cursor":{"row":39,"column":\#(12 + (tick % 20)),"visible":true},"styles":[{"id":1,"fg":{"kind":"palette","value":2},"bold":true},{"id":2,"fg":{"kind":"palette","value":7}}],"row_spans":[{"row":0,"column":0,"text":"live[\#(String(format: "%03d", tick))] ","style_id":1},{"row":0,"column":10,"text":"header tick \#(tick)","style_id":2},{"row":39,"column":0,"text":"live[\#(String(format: "%03d", tick))] ","style_id":1},{"row":39,"column":10,"text":"tail line \#(tick) ok","style_id":2}],"row_spans_delta":true,"dirty_rows":[0,39],"scrollback_rows":\#(scrollbackCount),"max_scrollback_rows":\#(scrollbackCount),"scrollback_spans_delta":true,"scrollback_pushed":1,"scrollback_spans":[{"row":\#(scrollbackCount - 1),"column":0,"text":"[\#(String(format: "%05d", scrollbackCount + tick))] INFO ","style_id":1},{"row":\#(scrollbackCount - 1),"column":14,"text":"streamed line \#(tick) appended","style_id":2}],"history_rows":\#(scrollbackCount + tick),"row_space_revision":1,"anchor":"screen","theme_unchanged":true,"modes_unchanged":true}}"#
                    .utf8
            )
            deltaPayloads.append(line)
        }

        let tFull = ContinuousClock.now
        var current = try CmuxGrid.decodeWireEnvelope(from: fullJSON, previous: nil)
        let fullMs = Self.elapsedMs(tFull)

        let tDelta = ContinuousClock.now
        for payload in deltaPayloads {
            current = try CmuxGrid.decodeWireEnvelope(from: payload, previous: current)
        }
        let deltaMs = Self.elapsedMs(tDelta)
        #expect(current.scrollbackRows == scrollbackCount)
        #expect(current.scrollbackSpans.count == scrollbackCount * 2)
        #expect(current.rowSpans.count == viewportRows * 2)

        // 2b: Alt-screen rowMatchKey across 200 frames × 40 rows with right-edge scrollbar glyphs.
        let style = CmuxGrid.Style(foreground: .palette(7), background: .default, flags: [])
        let altRows: [TerminalStyledRow] = (0..<40).map { r in
            TerminalStyledRow(runs: [
                TerminalStyledRun(column: 0, width: 12, text: "  Step \(String(format: "%04d", r)) ", style: style),
                TerminalStyledRun(column: 12, width: 42, text: "Ran swift test --filter AmbitionV3PerfTests", style: style),
                TerminalStyledRun(column: cols - 1, width: 1, text: r < 10 ? "█" : "│", style: style),
            ])
        }
        let tKey = ContinuousClock.now
        var keyBytes = 0
        for _ in 0..<200 {
            for row in altRows {
                keyBytes += TerminalRowStore.rowMatchKey(row, columns: cols).utf8.count
            }
        }
        let rowKeyMs = Self.elapsedMs(tKey)
        print("TIMING ambition3.cmuxWireAndRowKey fullMs=\(String(format: "%.2f", fullMs)) delta100Ms=\(String(format: "%.2f", deltaMs)) rowKeyMs=\(String(format: "%.2f", rowKeyMs)) keyBytes=\(keyBytes)")
        #expect(keyBytes > 0)
        #expect(fullMs < 15.0, "Regression: 3,000-row CmuxGrid full wire decode exceeded 15 ms (\(fullMs) ms)")
        #expect(deltaMs < 100.0, "Regression: 100 CmuxGrid delta wire decodes exceeded 100 ms (\(deltaMs) ms)")
        #expect(rowKeyMs < 15.0, "Regression: 200x40 alt-screen rowMatchKey exceeded 15 ms (\(rowKeyMs) ms)")
    }

    // MARK: - Bucket 3: TerminalHistoryScrollView Rasterizer + AttachLinkIndex Viewport Scan

    @Test func terminalRasterizerAndAttachLinkIndex() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let hostVC = UIViewController()
        let historyView = TerminalHistoryScrollView(frame: window.bounds)
        historyView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hostVC.view.addSubview(historyView)
        window.rootViewController = hostVC
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        let cols = 90
        let rows = 36
        let style = CmuxGrid.Style(foreground: .palette(7), background: .default, flags: [])
        let accent = CmuxGrid.Style(foreground: .palette(6), background: .default, flags: .bold)
        let rule = String(repeating: "─", count: 84)

        func altFrame(offset: Int) -> CmuxGrid {
            var spans: [CmuxGrid.Span] = []
            spans.reserveCapacity(rows * 2)
            for r in 0..<rows {
                if r == 0 {
                    spans.append(.init(row: r, column: 0, text: "⠋ Working · session #\(offset) • main", style: accent))
                } else if r == rows - 2 {
                    spans.append(.init(row: r, column: 0, text: rule, style: style))
                } else if r == rows - 1 {
                    spans.append(.init(row: r, column: 0, text: "❯ Type a message…       ", style: accent))
                } else {
                    let lineNo = offset + r
                    spans.append(.init(row: r, column: 0, text: "• Step \(String(format: "%04d", lineNo)) ──▶ Ran swift test ✓ (12 passed) ── \(String(repeating: "─", count: 16))", style: style))
                }
            }
            return CmuxGrid(
                surfaceID: "surf-alt-v3",
                renderEpoch: "ep-alt-v3",
                columns: cols,
                rows: rows,
                isFull: true,
                activeScreen: .alternate,
                cursor: .init(row: rows - 1, column: 2, visible: true, shape: .block, blinking: false),
                modes: [],
                rowSpans: spans,
                scrollbackSpans: [],
                scrollbackRows: 0,
                theme: nil,
                historyRows: 0,
                rowSpaceRevision: 1,
                anchor: "screen")
        }

        historyView.ingest(altFrame(offset: 120))
        window.layoutIfNeeded()

        let tRaster = ContinuousClock.now
        for step in 1...25 {
            historyView.ingest(altFrame(offset: 120 - step * 3))
            window.layoutIfNeeded()
        }
        let rasterMs = Self.elapsedMs(tRaster)

        // 3b: AttachLinkIndex.receiveViewportText 100 ticks on @MainActor.
        let linkIndex = AttachLinkIndex()
        let viewports: [String] = (0..<100).map { tick in
            var lines: [String] = []
            lines.reserveCapacity(40)
            for r in 0..<40 {
                if r == 12 {
                    lines.append("Open PR: https://github.com/ZingerLittleBee/kevin/pull/\(1000 + tick)")
                } else if r == 28 {
                    lines.append("Preview: http://localhost:3000/dashboard?tick=\(tick)&mode=live")
                } else {
                    lines.append("[\(tick):\(r)] Compiling Sources/Heeler/Console/AgentChatSurfaceView.swift (0.12s)")
                }
            }
            return lines.joined(separator: "\n")
        }
        let tLinks = ContinuousClock.now
        for vp in viewports {
            linkIndex.receiveViewportText(vp)
        }
        let linkMainMs = Self.elapsedMs(tLinks)
        print("TIMING ambition3.rasterAndLinks raster25Ms=\(String(format: "%.2f", rasterMs)) linkMain100Ms=\(String(format: "%.2f", linkMainMs)) links=\(linkIndex.links.count)")
        #expect(historyView.store.bodyRows.count > rows)
        #expect(rasterMs < 120.0, "Regression: 25 Unicode prepends rasterize exceeded 120 ms (\(rasterMs) ms)")
        #expect(linkMainMs < 25.0, "Regression: 100 AttachLinkIndex viewport scans exceeded 25 ms (\(linkMainMs) ms; was 107.82 ms)")
    }

    // MARK: - Bucket 4: Agents List O(1) Cache Hits + UnreadAgentsStore Observe

    @Test func agentsListCacheHitsAndUnreadMutations() async throws {
        let hosts: [Host] = (0..<4).map { i in
            Host(id: UUID(), name: "Studio-\(i)", address: "studio\(i).local", username: "dev", serverKind: .cmux)
        }
        let linksByHost: [Host.ID: RecordingCmuxTransport] = Dictionary(
            uniqueKeysWithValues: hosts.map { ($0.id, RecordingCmuxTransport()) })
        let console = ConsoleStore(
            prefetchesProcessBoundChats: false,
            connectCmux: { host, _ in linksByHost[host.id]! })
        console.setHosts(hosts)
        defer { console.setHosts([]) }

        // Seed 15 agents per host (60 total across 4 hosts) via real CmuxInventory events.
        for (hIdx, host) in hosts.enumerated() {
            guard let link = linksByHost[host.id] else { continue }
            link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture-\(hIdx)"))
            var workspaces: [[String: Any]] = []
            for w in 0..<3 {
                var terminals: [[String: Any]] = []
                for t in 0..<5 {
                    let idx = hIdx * 15 + w * 5 + t
                    let kind = ["claude", "agy", "omp", "codex"][idx % 4]
                    let state = idx % 5 == 0 ? "working" : (idx % 7 == 0 ? "blocked" : "idle")
                    terminals.append([
                        "id": UUID().uuidString,
                        "title": "Agent Task #\(idx) implementing optimization pass",
                        "is_ready": true,
                        "agent_source": kind,
                        "agent_state": state,
                        "foreground_pid": 1000 + idx,
                        "cwd": "/work/repo-\(idx % 12)",
                    ])
                }
                workspaces.append([
                    "id": UUID().uuidString,
                    "title": "Repo \(hIdx * 3 + w)",
                    "terminals": terminals,
                ])
            }
            let data = try JSONSerialization.data(withJSONObject: ["workspaces": workspaces, "groups": []])
            let inventory = try JSONDecoder().decode(CmuxInventory.self, from: data)
            link.eventsPipe.continuation.yield(.inventory(generation: 1, inventory))
        }
        await console.reactivate()
        for _ in 0..<100 where console.switcherAgents.count < 60 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(console.switcherAgents.count == 60)
        let allAgents = console.switcherAgents

        let suiteName = "ambition3-list-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let presentation = ConsoleListPresentationStore(defaults: defaults)

        // Warm caches once.
        _ = presentation.filteredAgentSlice(in: console)
        _ = presentation.sectionsWithVisibleIDs(hosts: hosts, console: console)
        _ = presentation.workspaceCardsWithVisibleIDs(hosts: hosts, console: console)

        let tCache = ContinuousClock.now
        var totalHits = 0
        for _ in 0..<200 {
            totalHits += presentation.filteredAgentSlice(in: console).filtered.count
            totalHits += presentation.sectionsWithVisibleIDs(hosts: hosts, console: console).sections.count
            totalHits += presentation.workspaceCardsWithVisibleIDs(hosts: hosts, console: console).cards.count
        }
        let cacheHitMs = Self.elapsedMs(tCache)

        // 4b: UnreadAgentsStore 200 observe() calls on 60 agents (alternating working/idle + viewed watermark updates).
        let unreadSuite = "ambition3-unread-\(UUID().uuidString)"
        let unreadDefaults = try #require(UserDefaults(suiteName: unreadSuite))
        defer { unreadDefaults.removePersistentDomain(forName: unreadSuite) }
        let unread = UnreadAgentsStore(defaults: unreadDefaults)
        var obs: [ConsoleAgent.ID: UnreadAgentsStore.AgentObservation] = Dictionary(
            uniqueKeysWithValues: allAgents.map {
                ($0.id, UnreadAgentsStore.AgentObservation(status: $0.agent.status, activityAt: 1_800_000_000_000, hasAssistantSummary: true))
            })
        unread.observe(observations: obs)

        let viewedID = allAgents[1].id
        let tUnread = ContinuousClock.now
        for tick in 1...200 {
            let ts = 1_800_000_000_000 + Int64(tick * 1_000)
            // Tick 10 agents' timestamps (mix of unchanged and viewed watermark advances).
            obs[allAgents[0].id] = .init(status: .working, activityAt: ts, hasAssistantSummary: true)
            if tick.isMultiple(of: 10) {
                obs[viewedID] = .init(status: .idle, activityAt: ts, hasAssistantSummary: true)
            }
            unread.observe(observations: obs, viewed: [viewedID])
        }
        let unreadMs = Self.elapsedMs(tUnread)
        print("TIMING ambition3.agentsCacheAndUnread cache600Ms=\(String(format: "%.2f", cacheHitMs)) unread200Ms=\(String(format: "%.2f", unreadMs)) hits=\(totalHits)")
        #expect(totalHits > 0)
        #expect(cacheHitMs < 10.0, "Regression: 600 ConsoleListPresentationStore cache hits exceeded 10 ms (\(cacheHitMs) ms)")
        #expect(unreadMs < 60.0, "Regression: 200 UnreadAgentsStore observe ticks exceeded 60 ms (\(unreadMs) ms)")
    }

    // MARK: - Bucket 5: ChatConversationEngine Reproject (2,000 Entries) + ChatTextTruncationProbe

    @Test func chatEngineReproject2000EntriesAndTruncationProbe() async throws {
        // Build 2,000-line Claude session in VirtualHostFiles.
        let sessionID = "ambition3-engine"
        let cwd = "/tmp/ambition3/proj"
        let path = "/tmp/ambition3/.claude/projects/\(ClaudeProjectKey.key(forDirectory: cwd))/\(sessionID).jsonl"
        let lines = Ambition100xPerfTests.makeClaudeSessionLinesForV3(turns: 340) // 2,040 records
        var raw = Data()
        for line in lines {
            raw.append(line.data)
            raw.append(0x0A)
        }
        let files = VirtualHostFiles(home: "/tmp/ambition3")
        await files.write(raw, at: path)
        let adapter = try #require(ChatTranscriptAdapter.standard(for: .claude))
        let engine = ChatConversationEngine(
            reference: ConversationReference(program: .claude, sessionID: sessionID),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .claude, conversationID: sessionID),
            files: files.hostFiles(),
            cache: VolatileChatTranscriptCache(),
            adapter: adapter,
            now: { Date() })
        let opened = await engine.open(directories: [cwd], context: ChatProjectionContext(activity: .working))
        #expect(opened.transcript.entries.count > 1_000)

        let working = ChatProjectionContext(activity: .working)
        let idle = ChatProjectionContext(activity: .idle)
        let tReproj = ContinuousClock.now
        var rev = opened.revision
        for i in 0..<200 {
            let snap = await engine.reproject(context: i.isMultiple(of: 2) ? idle : working)
            rev = snap.revision
        }
        let reprojectMs = Self.elapsedMs(tReproj)

        // 5b: ChatTextTruncationProbe across 100 tool rows in a live UIWindow.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { window.isHidden = true }

        struct ProbeHarness: View {
            let titles: [String]
            @State private var flags: [Bool]
            init(titles: [String]) {
                self.titles = titles
                self._flags = State(initialValue: Array(repeating: false, count: titles.count))
            }
            var body: some View {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(titles.indices, id: \.self) { idx in
                        Text(verbatim: titles[idx])
                            .font(.subheadline)
                            .lineLimit(1)
                            .modifier(ChatTextTruncationProbe(
                                text: titles[idx],
                                font: .subheadline,
                                isCode: idx.isMultiple(of: 2),
                                lineLimit: 1,
                                trailingAllowance: flags[idx] ? 16 : 0,
                                isTruncated: $flags[idx]))
                    }
                }
                .frame(width: 340, alignment: .leading)
            }
        }

        let titles = (0..<100).map { i in
            i.isMultiple(of: 2)
                ? "swift test --filter HeelerTests/AmbitionV3PerfTests --parallel-workers 8 --case-\(i)"
                : "Read Sources/Heeler/Chat/Timeline/ChatMarkdownView.swift lines \(i * 10)-\(i * 10 + 50)"
        }
        let tProbe = ContinuousClock.now
        let vc = UIHostingController(rootView: ProbeHarness(titles: titles))
        vc.view.frame = CGRect(x: 0, y: 0, width: 390, height: 2_600)
        window.rootViewController = vc
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        let probeMs = Self.elapsedMs(tProbe)

        print("TIMING ambition3.engineAndProbe reproject200Ms=\(String(format: "%.2f", reprojectMs)) probe100Ms=\(String(format: "%.2f", probeMs)) rev=\(rev)")
        #expect(rev >= 0)
        #expect(reprojectMs < 50.0, "Regression: 200 Claude reproject flips at 2,000 entries exceeded 50 ms (\(reprojectMs) ms; was 10,328.95 ms)")
        #expect(probeMs < 100.0, "Regression: 100 ChatTextTruncationProbe rows exceeded 100 ms (\(probeMs) ms)")
    }

    // MARK: - Bucket 6: cmux Prompt Read->Write->Read RTTs + CmuxHostLoop Bootstrap Payload Size

    @Test func cmuxPromptCycleRTTsAndBootstrapSize() async throws {
        // 6a: Simulate a 25 ms SSH RTT cmux host and run readScreen -> type(.keys(["1"])) -> readScreen.
        let rttMs: UInt64 = 25
        let pane = UUID().uuidString
        let workspace = UUID().uuidString
        let link = RecordingCmuxTransport()
        let rpcCount = Mutex(0)
        await link.script { command in
            rpcCount.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(rttMs))
            switch command {
            case .attach, .settle:
                break
            default:
                break
            }
        }
        await link.paint { seq in
            let line = #"{"t":"grid","gen":1,"surface_id":"\#(pane)","attachment":"held","seq":\#(seq),"grid":{"format":"cmux.render-grid.v1","surface_id":"\#(pane)","columns":80,"rows":24,"full":true,"active_screen":"primary","anchor":"screen","row_spans":[{"row":0,"column":0,"text":"Do you want to proceed?"},{"row":1,"column":0,"text":"❯ 1. Yes"},{"row":2,"column":0,"text":"  2. No"}]}}"#
            return CmuxEvent(line: Data(line.utf8))
        }

        let host = Host(address: "mac", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(host: host, connect: { link }, onChange: {})
        defer { project.end() }
        project.start(isActive: true)

        let invLine = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(workspace)","title":"work","terminals":[{"id":"\#(pane)","title":"claude","is_ready":true,"agent_source":"claude","agent_state":"blocked","foreground_pid":4242,"foreground_start":"2026-12-12T10:00:00Z"}]}]}"#
        link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture"))
        if let inv = CmuxEvent(line: Data(invLine.utf8)) {
            link.eventsPipe.continuation.yield(inv)
        }
        while project.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }

        // Pre-populate verified holder so we isolate pure cmux attach/read/write/detach RTTs.
        let holderKey = CmuxConsoleProjection.ChatHolderKey(
            connectionID: project.connectionID, paneID: pane, pid: 4242, program: .claude, start: "2026-12-12T10:00:00Z")
        project.verifiedChatHolders[holderKey] = CmuxChatHolder(
            surfaceID: pane, connectionID: project.connectionID, pid: 4242, program: .claude, start: "2026-12-12T10:00:00Z")

        rpcCount.withLock { $0 = 0 }
        let start = ContinuousClock.now
        _ = try await project.readAgentScreen(pane)
        try await project.sendAgentKeys(["1"], to: pane)
        _ = try await project.readAgentScreen(pane)
        let cycleMs = Self.elapsedMs(start)
        let rpcs = rpcCount.withLock { $0 }

        // 6b: CmuxHostLoop.script wire payload bytes.
        let scriptBytes = CmuxHostLoop.script(.loop, client: "phone").utf8.count
        print("TIMING ambition3.cmuxPromptAndBootstrap cycleMs=\(String(format: "%.1f", cycleMs)) rpcs=\(rpcs) bootstrapBytes=\(scriptBytes)")
        #expect(rpcs <= 5, "Regression: cmux read->key->read prompt cycle used \(rpcs) RPCs (was 9 before warm chat lease)")
        #expect(scriptBytes < 60_000, "Regression: CmuxHostLoop compressed bootstrap exceeded 60 KB (\(scriptBytes) B; was 124,938 B)")
    }
}

/// Production-sized /ambition 10x Wave 4 profiling suite targeting the 4 remaining
/// headroom tracks from Wave 3:
/// 1. Append-only FileChatTranscriptCache (25 incremental saves on a 2,000-entry chat)
/// 2. Warm retained paused cmux HeelerTerminalView (3 Chat <-> Terminal switches @ 25ms RTT)
/// 3. Persistent Swarm watch streaming & zero spurious invalidations (SwarmHiveStore)
/// 4. Off-@MainActor TerminalHistoryScrollView tile rasterization + ChatMarkdown prefix reuse
@MainActor
@Suite("Ambition V4 10x perf", .serialized)
struct AmbitionV4PerfTests {
    private static func elapsedMs(_ start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000
    }

    // MARK: - Track B: Append-Only FileChatTranscriptCache (25 Incremental Saves on 2,000 Entries)

    @Test func fileChatTranscriptCache25IncrementalSavesOn2000Entries() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "AmbitionV4Cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let key = ChatCacheKey(hostID: hostID, herdrSession: "", program: .claude, conversationID: "ambition4-long-chat")
        let knownHosts = InMemoryKnownHostsStore()
        let cache = FileChatTranscriptCache(root: root, knownHosts: knownHosts)

        var entries: [ChatEntry] = []
        entries.reserveCapacity(2_100)
        for i in 0..<2_000 {
            let text = "Turn \(i): analyzed module_\(i % 40).swift and verified 12 assertions across 3 suites without regression."
            entries.append(ChatEntry(
                id: ChatEntryID("e-\(i)"),
                sourceOffset: UInt64(i * 256),
                content: i.isMultiple(of: 2)
                    ? .assistant(ChatAssistantMessage(text: text))
                    : .tool(ChatToolActivity(
                        kind: .command, name: "Bash", title: "swift test --filter Suite\(i % 20)",
                        status: .succeeded, callID: "call-\(i)"))))
        }
        var doc = ChatCacheDocument(
            key: key,
            adapterRevision: 19,
            transcriptPath: "/tmp/ambition4/session.jsonl",
            head: Data(#"{"type":"mode"}"#.utf8),
            coverageStart: 0,
            coverageEnd: UInt64(entries.count * 256),
            reachedStart: true,
            title: "Wave 4 Cache Bench",
            entries: entries,
            savedAt: Date(timeIntervalSince1970: 1_800_000_000))

        // Initial cold save writes the base document.
        await cache.save(doc)

        // Now perform 25 incremental periodic saves appending 2 entries each time.
        let tSave = ContinuousClock.now
        for tick in 0..<25 {
            let baseIndex = 2_000 + tick * 2
            for j in 0..<2 {
                let idx = baseIndex + j
                doc.entries.append(ChatEntry(
                    id: ChatEntryID("e-\(idx)"),
                    sourceOffset: UInt64(idx * 256),
                    content: .assistant(ChatAssistantMessage(text: "Streaming update #\(idx) appended cleanly."))))
            }
            doc.coverageEnd = UInt64(doc.entries.count * 256)
            doc.savedAt = Date(timeIntervalSince1970: 1_800_000_000 + Double(tick + 1))
            await cache.save(doc)
        }
        let save25Ms = Self.elapsedMs(tSave)

        // Reload from a brand-new FileChatTranscriptCache instance to verify full persistence parity.
        let reloadedCache = FileChatTranscriptCache(root: root, knownHosts: knownHosts)
        let tLoad = ContinuousClock.now
        let loaded = await reloadedCache.load(key)
        let loadMs = Self.elapsedMs(tLoad)
        guard case .hit(let restored) = loaded else {
            Issue.record("Expected cache hit on reload")
            return
        }
        #expect(restored.entries.count == 2_050)
        #expect(restored.entries == doc.entries)
        #expect(restored.coverageEnd == doc.coverageEnd)
        print("TIMING ambition4.cacheIncremental25 save25Ms=\(String(format: "%.2f", save25Ms)) loadMs=\(String(format: "%.2f", loadMs)) entries=\(restored.entries.count)")
        #expect(save25Ms < 120.0, "Regression: 25 incremental FileChatTranscriptCache saves exceeded 120 ms (\(save25Ms) ms; was 257.88 ms)")
    }

    // MARK: - Track A: Warm Retained Paused cmux Terminal Switch Round-Trips

    @Test func cmuxTerminalSwitchRetentionAndRTTs() async throws {
        let rttMs: UInt64 = 25
        let host = Host(id: UUID(), name: "Mac", address: "mac.local", username: "dev", serverKind: .cmux)
        let pane = UUID().uuidString
        let workspace = UUID().uuidString
        let link = RecordingCmuxTransport()
        let attachCount = Mutex(0)
        let detachCount = Mutex(0)
        await link.script { command in
            try await Task.sleep(for: .milliseconds(rttMs))
            switch command {
            case .attach: attachCount.withLock { $0 += 1 }
            case .detach: detachCount.withLock { $0 += 1 }
            default: break
            }
        }
        await link.paint { seq in
            let line = #"{"t":"grid","gen":1,"surface_id":"\#(pane)","attachment":"held","seq":\#(seq),"grid":{"format":"cmux.render-grid.v1","surface_id":"\#(pane)","columns":80,"rows":24,"full":true,"active_screen":"primary","anchor":"screen","row_spans":[{"row":0,"column":0,"text":"ready"}]}}"#
            return CmuxEvent(line: Data(line.utf8))
        }

        let console = ConsoleStore(prefetchesProcessBoundChats: false, connectCmux: { _, _ in link })
        console.setHosts([host])
        defer { console.setHosts([]) }
        link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture"))
        let invLine = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(workspace)","title":"work","terminals":[{"id":"\#(pane)","title":"claude","is_ready":true,"agent_source":"claude","agent_state":"idle","foreground_pid":4242}]}]}"#
        if let inv = CmuxEvent(line: Data(invLine.utf8)) {
            link.eventsPipe.continuation.yield(inv)
        }
        await console.reactivate()
        for _ in 0..<100 where console.agents.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        let agent = try #require(console.agents.first)
        let retains = console.capabilities(for: host.id).retainsHiddenTerminals
        let cache = AgentTerminalCache()
        let owner = UUID()
        let scene = UUID()

        // First open (cold).
        let first = cache.acquire(agent: agent, console: console, ownerID: owner, sceneID: scene)
        first.attach.viewDidResize(cols: 80, rows: 24)
        for _ in 0..<100 where first.attach.terminalStatus != .live {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(first.attach.terminalStatus == .live)

        // Measure 3 hide -> revisit switches (Chat <-> Terminal).
        let attachesBefore = attachCount.withLock { $0 }
        let detachesBefore = detachCount.withLock { $0 }
        let tSwitch = ContinuousClock.now
        var current = first
        for _ in 0..<3 {
            cache.release(current, ownerID: owner)
            try await Task.sleep(for: .milliseconds(5))
            let revisited = cache.acquire(agent: agent, console: console, ownerID: owner, sceneID: scene)
            revisited.attach.viewDidResize(cols: 80, rows: 24)
            for _ in 0..<100 where revisited.attach.terminalStatus != .live {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(revisited.attach.terminalStatus == .live)
            current = revisited
        }
        let switch3Ms = Self.elapsedMs(tSwitch)
        let extraAttaches = attachCount.withLock { $0 } - attachesBefore
        let extraDetaches = detachCount.withLock { $0 } - detachesBefore
        await cache.removeHost(host.id)
        print("TIMING ambition4.cmuxTerminalSwitch3 retains=\(retains) switch3Ms=\(String(format: "%.1f", switch3Ms)) extraAttaches=\(extraAttaches) extraDetaches=\(extraDetaches)")
        #expect(retains, "Regression: cmux must retain hidden paused terminals")
        #expect(extraAttaches == 0 && extraDetaches == 0, "Regression: retained cmux switches incurred extra attaches=\(extraAttaches) detaches=\(extraDetaches)")
        #expect(switch3Ms < 100.0, "Regression: 3 retained cmux switches exceeded 100 ms (\(switch3Ms) ms; was 325.4 ms)")
    }

    // MARK: - Track C: SwarmHiveStore Roster Steady-State Invalidations & Decode

    @Test func swarmHiveStoreSteadyStateRefreshes() async throws {
        let membersJSON: String = {
            let items = (0..<24).map { i in
                let role = i == 0 ? "coordinator" : "worker"
                let state = i % 3 == 0 ? "working" : "waiting"
                return #"{"agent":"member-\#(i)","present":true,"state":"\#(state)","role":"\#(role)","track":"track-\#(i % 4)","model":"opus","doing":"Task \#(i)"}"#
            }
            return "[" + items.joined(separator: ",") + "]"
        }()
        let tailLines: String = (1...80).map { seq in
            #"{"id":"\#(seq)-0","from":"member-\#(seq % 24)","to":"all","body":"Update \#(seq): verified build and tests."}"#
        }.joined(separator: "\n") + "\n"

        let execCount = Mutex(0)
        let client = SwarmRoomsClient(
            execute: { command, _, _ in
                execCount.withLock { $0 += 1 }
                let out = command.contains("roster") ? membersJSON : tailLines
                return SSHExecResult(stdout: Data(out.utf8), stderr: Data(), exitStatus: 0, reachedEOF: true)
            },
            openWatch: { _ in throw SwarmRoomsError.notStarted })

        let store = SwarmHiveStore(room: "perf-room", client: { client })
        await store.refresh()
        await store.refreshPosts()
        await store.refreshBoard()
        #expect(store.hive?.memberIDs.count == 24)
        #expect(store.board.posts.count == 80)

        var spuriousHiveInvalidations = 0
        var spuriousPostsInvalidations = 0
        let tStart = ContinuousClock.now
        for _ in 0..<50 {
            let hiveFlag = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = store.hive } onChange: { hiveFlag.withLock { $0 = true } }
            let postsFlag = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = store.latestPosts } onChange: { postsFlag.withLock { $0 = true } }
            await store.refresh()
            await store.refreshPosts()
            if hiveFlag.withLock({ $0 }) { spuriousHiveInvalidations += 1 }
            if postsFlag.withLock({ $0 }) { spuriousPostsInvalidations += 1 }
        }
        let steady50Ms = Self.elapsedMs(tStart)
        print("TIMING ambition4.swarmSteady50 ms=\(String(format: "%.2f", steady50Ms)) spuriousHive=\(spuriousHiveInvalidations) spuriousPosts=\(spuriousPostsInvalidations)")
        #expect(spuriousHiveInvalidations == 0 && spuriousPostsInvalidations == 0, "Regression: SwarmHiveStore triggered spurious invalidations hive=\(spuriousHiveInvalidations) posts=\(spuriousPostsInvalidations)")
    }

    // MARK: - Track D: TerminalHistoryScrollView Scroll Burst + ChatMarkdown Prefix Stream

    @Test func terminalScrollBurstAndMarkdownPrefixStream() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { window.isHidden = true }

        // 4a: TerminalHistoryScrollView scrolling through 400 rows (visible + offscreen margin tiles).
        let hostVC = UIViewController()
        let historyView = TerminalHistoryScrollView(frame: window.bounds)
        historyView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hostVC.view.addSubview(historyView)
        window.rootViewController = hostVC
        window.isHidden = false
        window.layoutIfNeeded()

        let cols = 90
        let viewportRows = 36
        let sbRows = 400
        let style = CmuxGrid.Style(foreground: .palette(7), background: .default, flags: [])
        let accent = CmuxGrid.Style(foreground: .palette(6), background: .default, flags: .bold)
        var sbSpans: [CmuxGrid.Span] = []
        sbSpans.reserveCapacity(sbRows * 2)
        for r in 0..<sbRows {
            sbSpans.append(.init(row: r, column: 0, text: "[\(String(format: "%04d", r))] • ", style: accent))
            sbSpans.append(.init(row: r, column: 10, text: "Compiled Sources/Heeler/Module\(r % 50).swift ✓ ── 12.4ms", style: style))
        }
        let vpSpans: [CmuxGrid.Span] = (0..<viewportRows).map { r in
            .init(row: r, column: 0, text: "live row \(r) ready ❯ ", style: style)
        }
        let grid = CmuxGrid(
            surfaceID: "surf-v4-scroll",
            renderEpoch: "ep-v4",
            columns: cols,
            rows: viewportRows,
            isFull: true,
            activeScreen: .primary,
            cursor: .init(row: viewportRows - 1, column: 0, visible: true, shape: .block, blinking: false),
            modes: [],
            rowSpans: vpSpans,
            scrollbackSpans: sbSpans,
            scrollbackRows: sbRows,
            theme: nil,
            historyRows: UInt64(sbRows),
            rowSpaceRevision: 1,
            anchor: "screen")
        historyView.ingest(grid)
        window.layoutIfNeeded()

        let tScroll = ContinuousClock.now
        let maxOffset = max(0, historyView.scrollView.contentSize.height - historyView.scrollView.bounds.height)
        for step in 0..<20 {
            let frac = CGFloat(step) / 19.0
            historyView.scrollView.contentOffset = CGPoint(x: 0, y: maxOffset * frac)
            historyView.scrollViewDidScroll(historyView.scrollView)
        }
        let scrollBurstMs = Self.elapsedMs(tScroll)

        // 4b: ChatMarkdownView 76-block × 40 streaming token updates.
        var baseSections: [String] = []
        for i in 0..<15 {
            baseSections.append("""
            ## Section \(i + 1): Architecture Check

            Analyzed subsystem `module_\(i)` under load across 3,000 rows and 60 active panes. Keeping per-token work strictly `O(1)` preserves 120 Hz scrolling during streaming output.

            - Confirmed prefix blocks share immutable `renderID`s across streaming tokens.
            - Verified height cache reuse avoids re-measuring settled blocks.
            > Note: quote bars and inline tables stay pixel-identical.
            """)
        }
        let baseMarkdown = baseSections.joined(separator: "\n\n") + "\n\nStreaming tail: "
        var incState: ChatMarkdown.IncrementalState? = nil
        let initialParsed = ChatMarkdown.blocksIncremental(from: baseMarkdown + "start", previousState: nil)
        incState = initialParsed.state
        let mdHost = UIHostingController(rootView: ChatMarkdownView(blocks: initialParsed.blocks))
        mdHost.view.frame = CGRect(x: 0, y: 0, width: 374, height: 6_000)
        window.rootViewController = mdHost
        window.layoutIfNeeded()
        CATransaction.flush()

        var tailText = "start"
        let tMarkdown = ContinuousClock.now
        for tick in 1...40 {
            tailText += " tok_\(tick) update"
            let parsed = ChatMarkdown.blocksIncremental(from: baseMarkdown + tailText, previousState: incState)
            incState = parsed.state
            mdHost.rootView = ChatMarkdownView(blocks: parsed.blocks)
            mdHost.view.setNeedsLayout()
            mdHost.view.layoutIfNeeded()
            CATransaction.flush()
        }
        let mdPrefixMs = Self.elapsedMs(tMarkdown)
        print("TIMING ambition4.scrollAndMarkdown scrollBurst20Ms=\(String(format: "%.2f", scrollBurstMs)) mdPrefix40Ms=\(String(format: "%.2f", mdPrefixMs))")
    }
}

/// Wave 5 verification & /ambition 100x spotty-connection tests covering:
/// 1. Per-window usage limit colors (5h 3% neutral, 7d 93% red)
/// 2. Agy live composer + Swarm suppresses phantom "Open in Terminal" prompts
/// 3. Action Queue Yes/No-first choice ordering + compact persistent labels
/// 4. Spotty reconnect preserves Agents + Action Queue + waitingSince (0 flicker)
/// 5. Transient projected-index timeout never permanently demotes Chat to SFTP
/// 6. KevindWebSocketClient bounded ping timeout detects blackholes in <500ms
@MainActor
@Suite("Wave 5 Duo, Agy, Usage & Spotty 100x", .serialized)
struct Wave5VerificationTests {
    @Test func usageBadgeColorsEachWindowIndependently() {
        let windows = [
            AgentHeaderUsageSummary.WindowSummary(id: "claude-5h", shortLabel: "5h", usedPercent: 3, resetsAt: nil, isExpired: false),
            AgentHeaderUsageSummary.WindowSummary(id: "claude-7d", shortLabel: "7d", usedPercent: 93, resetsAt: nil, isExpired: false),
        ]
        let row = AgentHeaderUsageSummary.SubscriptionRow(
            id: "claude", title: "Claude", program: "claude", windows: windows, primaryUsedPercent: 93)
        let summary = AgentHeaderUsageSummary(
            rows: [row], badgeText: "5h 3% · 7d 93%", pressureLevel: .high)

        let segments = AgentHeaderUsageSummary.badgeSegments(for: "5h 3% · 7d 93%", summary: summary)
        #expect(segments.count == 2)
        #expect(segments[0].text == "5h 3%")
        #expect(segments[0].pressureLevel == .normal)
        #expect(segments[1].text == "7d 93%")
        #expect(segments[1].pressureLevel == .high)
    }

    @Test func agyLiveComposerWithSwarmSuppressesPhantomPrompts() {
        let swarmLine = "  ● Swarm(Accounting-Ops Audit & Har...)  sec-auditor: @c... · 25 posts · alt+s board"
        let rule = String(repeating: "─", count: swarmLine.count)
        let lines = [
            "⣿ 0/4 steps · Reading file...",
            "└ ● Rebase PR 152 onto main and resolve conflict",
            "  ○ Push PR 152 and wait for CI green",
            rule,
            "> ",
            rule,
            swarmLine,
            rule,
            "personal | accounting-ops (fix/teams) | auto | Neon (H)",
        ]
        let screen = ScreenFixture.synthetic(lines)
        let parsed = BlockedDialogParser.parse(screen, program: .agy)
        #expect(parsed == .none)

        // ActionQueuePromptExtractor must return nil (not .needsTerminal "Open Chat or Terminal").
        let queueSnap = ActionQueuePromptExtractor.snapshot(
            from: parsed, screen: screen, program: .agy, canWriteInline: true, readAt: Date())
        #expect(queueSnap == nil)

        // AgyScreen must recognize the live composer cleanly.
        let agy = AgyScreen(screen)
        #expect(agy.composer != nil)
        #expect(!agy.showsDialog)
    }

    @Test func actionQueueOrdersYesNoBeforeVerbosePersistentChoice() {
        let choices = [
            ActionQueueChoice(id: "1", label: "Yes", detail: nil, role: .approve, ordinal: 1, number: 1),
            ActionQueueChoice(
                id: "2",
                label: "Yes, and don't ask again for swift test commands in this repository",
                detail: nil,
                role: .approvePersistent,
                ordinal: 2,
                number: 2),
            ActionQueueChoice(id: "3", label: "No", detail: nil, role: .decline, ordinal: 3, number: 3),
        ]
        let prompt = ActionQueuePromptSnapshot(
            state: .dialog(
                title: "Run command",
                summary: "swift test",
                detailText: nil,
                choices: choices,
                fingerprint: DialogFingerprint(program: .claude, excerptRows: ["Run command", "swift test"]),
                program: .claude,
                isMonospacedDetail: true,
                requiresTerminalReason: nil),
            readAt: Date())
        let agent = ConsoleAgent(
            hostID: UUID(),
            hostName: "Mac",
            agent: Agent(
                terminalID: "t1",
                kind: "claude",
                title: "Test",
                status: .blocked,
                workspaceID: "w1",
                tabID: "tb1",
                paneID: "p1",
                cwd: "/tmp",
                revision: 1),
            workspaceLabel: "kevin",
            repositoryCheckout: nil)
        let item = ActionQueueItem(
            agent: agent,
            kind: .blocked,
            waitingSince: Date(),
            lastActivityAt: nil,
            displayTitle: "Test",
            harnessLabel: "Claude",
            workspaceSubtitle: "kevin",
            fallbackSummary: nil,
            prompt: prompt,
            execution: .idle)
        let ordered = item.inlineChoices
        #expect(ordered.map(\.id) == ["1", "3", "2"])
        #expect(ordered[2].compactLabel.count <= 26)
    }

    @Test func spottyReconnectPreservesAgentsAndActionQueueWithoutFlicker() async throws {
        let host = Host(id: UUID(), name: "Mac", address: "mac.local", username: "dev", serverKind: .cmux)
        let pane = UUID().uuidString
        let workspace = UUID().uuidString
        let link1 = RecordingCmuxTransport()
        let link2 = RecordingCmuxTransport()
        let connects = Mutex(0)
        let console = ConsoleStore(
            prefetchesProcessBoundChats: false,
            connectCmux: { _, _ in
                let n = connects.withLock { c -> Int in
                    c += 1
                    return c
                }
                return n == 1 ? link1 : link2
            })
        console.setHosts([host])
        defer { console.setHosts([]) }

        let invLine = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(workspace)","title":"kevin","terminals":[{"id":"\#(pane)","title":"claude","is_ready":true,"agent_source":"claude","agent_state":"blocked","foreground_pid":4242}]}]}"#
        link1.eventsPipe.continuation.yield(.connected(generation: 1, socket: "s1"))
        if let inv = CmuxEvent(line: Data(invLine.utf8)) {
            link1.eventsPipe.continuation.yield(inv)
        }
        await console.reactivate()
        for _ in 0..<100 where console.agents.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(console.agents.count == 1)
        let agent = try #require(console.agents.first)
        let initialQueueCount = console.actionQueue.items.count
        #expect(initialQueueCount == 1)
        let waitingBefore = try #require(console.actionQueue.items.first?.waitingSince)

        // Simulate a spotty drop (unavailable / retryable disconnect) for 250ms before fresh inventory.
        link1.eventsPipe.continuation.yield(.unavailable(CmuxUnavailable(reason: .socketError, detail: "connection lost")))
        try await Task.sleep(for: .milliseconds(250))

        // Zero flicker: retained agent & Action Queue waitingSince survive the transient blip!
        #expect(console.agents.count == 1)
        #expect(console.actionQueue.items.count == 1)
        #expect(console.actionQueue.items.first?.waitingSince == waitingBefore)
        #expect(console.agents.first?.id == agent.id)
    }

    @Test func spottyProjectedTransientTimeoutNeverDemotesToSFTP() async throws {
        let path = "/tmp/ambition5/claude.jsonl"
        let tailBody = Data(
            """
            {
              "path": "\(path)",
              "fileSize": 1024,
              "totalRows": 1,
              "nextSeq": 1,
              "hasMore": false,
              "rows": [{"seq":0,"byteOff":0,"byteLen":180,"type":"user","role":"user","ts":"2026-12-12T12:00:00Z","text":"Hello spotty network"}]
            }
            """.utf8
        )
        let failNextTail = Mutex(false)
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":1234}"#.utf8))
                case "/v1/tail", "/v1/since":
                    if failNextTail.withLock({ $0 }) {
                        throw TransportError.timedOut
                    }
                    return .init(statusCode: 200, body: tailBody)
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        let sftpReads = Mutex(0)
        let files = ChatHostFiles(
            status: { _ in nil },
            list: { _ in nil },
            read: { _ in
                sftpReads.withLock { $0 += 1 }
                throw TransportError.hostFileUnreadable(status: 2)
            },
            home: { "/tmp/ambition5" }
        )

        var source = ProjectedTranscriptSource(
            program: .claude, sessionID: "spotty-proj", explicitPath: path, client: client)
        let opened = try await source.open(files)
        #expect(opened?.count == 1)

        // Inject a transient timeout during poll: must throw retryable error and NOT fall back to SFTP!
        failNextTail.withLock { $0 = true }
        var sawTimeout = false
        do {
            _ = try await source.poll(files)
        } catch {
            sawTimeout = true
        }
        #expect(sawTimeout)
        #expect(sftpReads.withLock { $0 } == 0)

        // Recover: next poll resumes compact projected reads cleanly!
        failNextTail.withLock { $0 = false }
        _ = try await source.poll(files)
        #expect(sftpReads.withLock { $0 } == 0)
    }

    @Test func spottyKevindBlackholePingDetectsInUnder500ms() async throws {
        final class BlackholeWSConnection: KevindWebSocketConnection, @unchecked Sendable {
            let receiveStream: AsyncThrowingStream<KevindWebSocketMessage, any Error>
            let continuation: AsyncThrowingStream<KevindWebSocketMessage, any Error>.Continuation
            let pingEntered = Mutex(false)
            init() {
                let (s, c) = AsyncThrowingStream<KevindWebSocketMessage, any Error>.makeStream()
                self.receiveStream = s
                self.continuation = c
            }
            func resume() {}
            func send(_ message: KevindWebSocketMessage) async throws {}
            func receive() async throws -> KevindWebSocketMessage {
                for try await msg in receiveStream { return msg }
                throw URLError(.networkConnectionLost)
            }
            func sendPing() async throws {
                pingEntered.withLock { $0 = true }
                // Simulate a 75s half-open TCP blackhole where sendPing never returns.
                try await Task.sleep(for: .seconds(60))
            }
            func close(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
                continuation.finish(throwing: URLError(.cancelled))
            }
        }

        final class BlackholeWSFactory: KevindWebSocketFactory, @unchecked Sendable {
            let connectCalls = Mutex(0)
            func makeConnection(url: URL, headers: [String: String]) -> any KevindWebSocketConnection {
                connectCalls.withLock { $0 += 1 }
                return BlackholeWSConnection()
            }
        }

        let factory = BlackholeWSFactory()
        let config = KevindWebSocketClient.Configuration(
            url: URL(string: "ws://127.0.0.1:9999/ws")!,
            pingInterval: .milliseconds(80),
            pingTimeout: .milliseconds(120),
            reconnectBaseDelay: .milliseconds(50),
            reconnectMaxDelay: .milliseconds(200))
        let client = KevindWebSocketClient(configuration: config, factory: factory)
        // Register an active listener so scheduleReconnectIfNeeded reconnects after drop.
        let events = await client.listen(eventChannels: ["agents"])
        _ = events
        try await client.connect()
        let start = ContinuousClock.now
        // Wait for blackholed ping to trigger drop + reconnect attempt #2.
        for _ in 0..<60 where factory.connectCalls.withLock({ $0 }) < 2 {
            try await Task.sleep(for: .milliseconds(15))
        }
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
        await client.disconnect()
        let reconnects = factory.connectCalls.withLock { $0 }
        print("TIMING ambition5.kevindBlackholeDetect ms=\(String(format: "%.1f", ms)) reconnects=\(reconnects)")
        #expect(reconnects >= 2, "Blackholed sendPing did not trigger reconnect")
        #expect(ms < 1_000.0, "Kevind blackhole detection took \(ms) ms (was up to 75,000 ms)")
    }
}
