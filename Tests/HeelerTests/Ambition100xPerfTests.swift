import Foundation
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
        var encoder = CmuxGridEncoder()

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

        _ = encoder.encode(base)
        _ = store.ingest(base, localColumns: cols, localRows: viewportRows)

        // Stream 100 incremental 1-line pushes over a 3,000-row scrollback.
        var rolling = scrollbackSpans
        var encodeMs = 0.0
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

            let t0 = ContinuousClock.now
            _ = encoder.encode(frame)
            encodeMs += Self.elapsedMs(t0)

            let t1 = ContinuousClock.now
            _ = store.ingest(frame, localColumns: cols, localRows: viewportRows)
            ingestMs += Self.elapsedMs(t1)
        }

        let totalMs = encodeMs + ingestMs
        print("TIMING ambition2.terminal3000x100 encodeMs=\(String(format: "%.2f", encodeMs)) ingestMs=\(String(format: "%.2f", ingestMs)) totalMs=\(String(format: "%.2f", totalMs))")
        #expect(store.bodyRows.count >= scrollbackCount)
        #expect(totalMs < 600, "Regression: 3,000-row scrollback encode+ingest exceeded 600 ms (\(totalMs) ms)")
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
