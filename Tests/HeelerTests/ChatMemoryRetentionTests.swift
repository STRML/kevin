import CoreGraphics
import Foundation
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("Chat memory retention", .serialized)
struct ChatMemoryRetentionTests {
    @Test func projectionCacheEvictsLeastRecentlyUsedAndPrunesStaleIDs() {
        let cache = ChatTimelineProjection.Cache(maximumEntries: 2)
        let rowA = ChatRowID.entry(ChatEntryID("a"))
        let rowB = ChatRowID.entry(ChatEntryID("b"))
        let rowC = ChatRowID.entry(ChatEntryID("c"))
        let key = ChatTimelineProjection.Cache.Key(
            segmentDigest: 1, folds: true, foldsFinishedTurns: true, isLive: false, openHeaders: [])
        let emptyEntry = ChatTimelineProjection.Cache.Entry(
            rows: [],
            owners: [],
            trajectory: ChatTimelineProjection.Trajectory(rowIDs: [], shownIDs: [], turnHeader: nil))

        cache.store(id: rowA, key: key, entry: emptyEntry)
        cache.store(id: rowB, key: key, entry: emptyEntry)
        // Touch `rowA` so `rowB` becomes the least recently used entry.
        #expect(cache.lookup(id: rowA, key: key) != nil)
        cache.store(id: rowC, key: key, entry: emptyEntry)

        #expect(cache.count == 2)
        #expect(cache.lookup(id: rowA, key: key) != nil)
        #expect(cache.lookup(id: rowB, key: key) == nil)
        #expect(cache.lookup(id: rowC, key: key) != nil)

        cache.prune(keeping: [rowC])
        #expect(cache.count == 1)
        #expect(cache.lookup(id: rowA, key: key) == nil)
        #expect(cache.lookup(id: rowC, key: key) != nil)

        cache.removeAll()
        #expect(cache.count == 0)
    }

    @Test func claudeRecordDecodeSkipsHeavyUnusedLinesAndBoundsPayloads() throws {
        let giantThinking = String(repeating: "x", count: 80_000)
        let giantPrompt = String(repeating: "p", count: 80_000)
        let giantCommand = String(repeating: "c", count: 80_000)
        let giantMeta = String(repeating: "m", count: 50_000)

        let snapshotJSON = #"{"type":"file-history-snapshot","trackedFileBackups":{"a.swift":{"version":1,"backupTime":"2026-10-16"}}}"#
        let progressJSON = #"{"type":"progress","uuid":"pr1","parentUuid":"u0","message":{"role":"assistant","content":[{"type":"thinking","thinking":"\#(giantThinking)"}]}}"#
        let assistantJSON = #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"id":"m1","role":"assistant","content":[{"type":"thinking","thinking":"\#(giantThinking)"},{"type":"tool_use","id":"tu1","name":"Agent","input":{"description":"Run worker","prompt":"\#(giantPrompt)","subagent_type":"general-purpose"}},{"type":"tool_use","id":"tu2","name":"Bash","input":{"command":"\#(giantCommand)","description":"Run command"}}]}}"#
        let metaNoiseJSON = #"{"type":"user","uuid":"um1","parentUuid":"a1","isMeta":true,"message":{"role":"user","content":[{"type":"text","text":"<local-command-caveat>\#(giantMeta)</local-command-caveat>"}]}}"#
        let metaImageJSON = #"{"type":"user","uuid":"um2","parentUuid":"a1","isMeta":true,"message":{"role":"user","content":[{"type":"text","text":"[Image: source: /tmp/screenshot.png]"}]}}"#
        let sourceToolUserJSON = #"{"type":"user","uuid":"ut1","parentUuid":"a1","sourceToolUseID":"tu1","message":{"role":"user","content":[{"type":"text","text":"\#(giantMeta)"}]}}"#
        let readResultJSON = #"{"type":"user","uuid":"ur1","parentUuid":"a1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu2","content":"ok"}]},"toolUseResult":{"type":"read","filePath":"/tmp/a.swift","content":"\#(giantThinking)"}}"#

        let snapshotLine = ClaudeLine.decode(ChatLine(offset: 0, data: Data(snapshotJSON.utf8)))
        #expect(snapshotLine == .metadata(.other("file-history-snapshot")))

        guard case .record(let progress) = ClaudeLine.decode(ChatLine(offset: 0, data: Data(progressJSON.utf8))) else {
            Issue.record("expected progress record")
            return
        }
        #expect(progress.kind == .progress)
        #expect(progress.blocks.isEmpty)

        guard case .record(let assistant) = ClaudeLine.decode(ChatLine(offset: 0, data: Data(assistantJSON.utf8))) else {
            Issue.record("expected assistant record")
            return
        }
        guard case .thinking(let cappedThinking) = assistant.blocks[0] else {
            Issue.record("expected thinking block")
            return
        }
        #expect(cappedThinking.utf8.count == ClaudeRecord.thinkingContentCap)
        guard case .toolUse(let agentUse) = assistant.blocks[1], case .toolUse(let bashUse) = assistant.blocks[2] else {
            Issue.record("expected tool_use blocks")
            return
        }
        #expect(agentUse.input.prompt == nil)
        #expect(agentUse.input.description == "Run worker")
        #expect(bashUse.input.command?.utf8.count == ClaudeRecord.toolCommandCap)

        guard case .record(let metaNoise) = ClaudeLine.decode(ChatLine(offset: 0, data: Data(metaNoiseJSON.utf8))) else {
            Issue.record("expected meta noise record")
            return
        }
        #expect(metaNoise.blocks.isEmpty)

        guard case .record(let metaImage) = ClaudeLine.decode(ChatLine(offset: 0, data: Data(metaImageJSON.utf8))) else {
            Issue.record("expected meta image record")
            return
        }
        #expect(metaImage.texts == ["[Image: source: /tmp/screenshot.png]"])

        guard case .record(let sourceTool) = ClaudeLine.decode(ChatLine(offset: 0, data: Data(sourceToolUserJSON.utf8))) else {
            Issue.record("expected sourceToolUseID record")
            return
        }
        #expect(sourceTool.blocks.isEmpty)

        guard case .record(let readResult) = ClaudeLine.decode(ChatLine(offset: 0, data: Data(readResultJSON.utf8))) else {
            Issue.record("expected tool result record")
            return
        }
        #expect(readResult.toolResult?.result?.fileChanges == nil)
    }

    @Test func claudeBrowseEvictionIsOnByDefaultAndEngineShedsMemory() async throws {
        var lines: [String] = []
        var leaf: String?
        let output = String(repeating: "output ", count: 200)
        for index in 1...250 {
            let parent = leaf.map { "\"\($0)\"" } ?? "null"
            lines.append(#"{"type":"user","uuid":"p\#(index)","parentUuid":\#(parent),"message":{"role":"user","content":"Run step \#(index)"},"promptSource":"typed","origin":{"kind":"human"}}"#)
            lines.append(#"{"type":"assistant","uuid":"a\#(index)","parentUuid":"p\#(index)","message":{"id":"m\#(index)","role":"assistant","content":[{"type":"tool_use","id":"toolu_\#(index)","name":"Bash","input":{"command":"echo \#(index)","description":"Run \#(index)"}}]},"apiBlockIndex":0}"#)
            lines.append(#"{"type":"user","uuid":"r\#(index)","parentUuid":"a\#(index)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_\#(index)","content":"\#(output)"}]},"toolUseResult":{"stdout":"\#(output)","stderr":"","interrupted":false}}"#)
            lines.append(#"{"type":"assistant","uuid":"b\#(index)","parentUuid":"r\#(index)","message":{"id":"m\#(index)b","role":"assistant","content":[{"type":"text","text":"Step \#(index) done."}]},"apiBlockIndex":0}"#)
            lines.append(#"{"type":"system","subtype":"turn_duration","uuid":"t\#(index)","parentUuid":"b\#(index)","durationMs":800}"#)
            leaf = "t\(index)"
        }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        let session = "00000000-0000-4000-8000-0000000000dd"
        let path = "/home/dev/.claude/projects/-home-dev-proj/\(session).jsonl"
        let files = VirtualHostFiles()
        await files.write(data, at: path)

        let engine = ChatConversationEngine(
            reference: ConversationReference(program: .claude, sessionID: session),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .claude, conversationID: session),
            files: files.hostFiles(), cache: VolatileChatTranscriptCache(),
            adapter: try #require(ChatTranscriptAdapter.standard(for: .claude)), now: { Date() })
        await engine.setWindowLimit(count: 150, bytes: 128 << 10)

        let reading = ChatProjectionContext(activity: .idle, followsTail: false)
        var snapshot = await engine.open(directories: ["/home/dev/proj"], context: reading)
        var pages = 0
        while snapshot.older != .reachedStart, pages < 100 {
            snapshot = await engine.loadOlder(context: reading, automatic: false)
            pages += 1
        }
        let holdsTail = await engine.holdsLiveTail
        #expect(holdsTail, "browse eviction should be enabled by default")
        #expect(snapshot.transcript.entries.count <= 260)
        await engine.shedInactiveMemory()
    }

    @Test func timelineControllerPrunesCacheClearsOnPressureAndPinsAboveGap() async throws {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let model = ChatTimelineModel()
        controller.timelineModel = model
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        // Turn 0..<30 settled, then Turn 30 open right above the history gap.
        var entries: [ChatEntry] = []
        var turns: [ChatTurn] = []
        for turn in 0..<30 {
            let base = turn * 10
            let uID = ChatEntryID("u\(turn)")
            entries.append(ChatEntry(id: uID, sourceOffset: UInt64(base), content: .user(ChatUserMessage(text: "Prompt \(turn)"))))
            entries.append(ChatEntry(
                id: ChatEntryID("t\(turn)"), sourceOffset: UInt64(base + 1),
                content: .tool(ChatToolActivity(kind: .command, name: "Bash", title: "echo \(turn)", status: .succeeded))))
            entries.append(ChatEntry(id: ChatEntryID("a\(turn)"), sourceOffset: UInt64(base + 2), content: .assistant(ChatAssistantMessage(text: "Answer \(turn)"))))
            turns.append(ChatTurn(firstEntryID: uID, ending: .completed))
        }
        let openUserID = ChatEntryID("open-u")
        let openTool1 = ChatEntryID("open-t1")
        let aboveGapID = ChatEntryID("above-gap")
        let gapID = ChatEntryID("history-gap")
        let trailingUserID = ChatEntryID("tail-u")
        entries.append(ChatEntry(id: openUserID, sourceOffset: 400, content: .user(ChatUserMessage(text: "Current turn\nLine 2\nLine 3"))))
        entries.append(ChatEntry(
            id: openTool1, sourceOffset: 401,
            content: .tool(ChatToolActivity(kind: .command, name: "Bash", title: "step 1", status: .succeeded))))
        entries.append(ChatEntry(
            id: aboveGapID, sourceOffset: 402,
            content: .assistant(ChatAssistantMessage(text: "Anchor answer right above gap"))))
        entries.append(ChatEntry(id: gapID, sourceOffset: 403, content: .divider(ChatDivider(kind: .skippedHistory))))
        entries.append(ChatEntry(id: trailingUserID, sourceOffset: 404, content: .user(ChatUserMessage(text: "Live tail prompt"))))
        entries.append(ChatEntry(id: ChatEntryID("tail-a"), sourceOffset: 405, content: .assistant(ChatAssistantMessage(text: "Live tail answer"))))
        turns.append(ChatTurn(firstEntryID: openUserID, ending: nil))
        turns.append(ChatTurn(firstEntryID: trailingUserID, ending: nil))

        let signals = ChatTurnSignals(
            activity: .idle, isBackgroundWorkRunning: false, foldsFinishedTurns: true, isLive: false, olderAwaitsUser: false)
        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(entries: entries, pending: [], older: .available, entriesRevision: 1),
            turns: turns, precedingTurnEnd: nil, signals: signals, isReady: true)
        await model.settled()
        controller.apply(model.state)
        window.layoutIfNeeded()
        #expect(controller.projectionCacheCount == 30)

        // Scroll so `aboveGapID` and `history-gap` sit in the middle of the viewport.
        let timeline = controller.timeline
        let rowLayout = try #require(timeline.collectionViewLayout as? ChatTimelineLayout)
        let gapRowID = ChatRowID.entry(gapID)
        let aboveGapRowID = ChatRowID.entry(aboveGapID)
        let gapIdx = try #require(rowLayout.itemIDs().firstIndex(of: gapRowID))
        let gapAttrs = try #require(timeline.layoutAttributesForItem(at: IndexPath(item: gapIdx, section: 0)))
        let targetY = max(0, min(gapAttrs.frame.midY - timeline.bounds.height / 2, timeline.contentSize.height - timeline.bounds.height))
        controller.scrollViewWillBeginDragging(timeline)
        timeline.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
        controller.scrollViewDidEndDragging(timeline, willDecelerate: false)
        window.layoutIfNeeded()

        let aboveIdxBefore = try #require(rowLayout.itemIDs().firstIndex(of: aboveGapRowID))
        let aboveTopBefore = try #require(timeline.layoutAttributesForItem(at: IndexPath(item: aboveIdxBefore, section: 0))).frame.minY - timeline.contentOffset.y

        // Simulate `loadNewer` where an older group forms above `aboveGapID`, a turn is evicted from the top, and entries insert where `gap` was.
        var nextEntries = Array(entries.dropFirst(6)) // drops 2 oldest turns
        let openTool2 = ChatEntryID("open-t2")
        let openTool1Pos = try #require(nextEntries.firstIndex { $0.id == openTool1 })
        nextEntries.insert(
            ChatEntry(
                id: openTool2, sourceOffset: 401,
                content: .tool(ChatToolActivity(kind: .command, name: "Bash", title: "step 2", status: .succeeded))),
            at: openTool1Pos + 1)
        let gapPos = try #require(nextEntries.firstIndex { $0.id == gapID })
        nextEntries.remove(at: gapPos)
        nextEntries.insert(
            ChatEntry(id: ChatEntryID("joined-1"), sourceOffset: 403, content: .assistant(ChatAssistantMessage(text: "Joined forward page row"))),
            at: gapPos)
        let nextTurns = Array(turns.dropFirst(2))

        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(entries: nextEntries, pending: [], older: .available, entriesRevision: 2),
            turns: nextTurns, precedingTurnEnd: nil, signals: signals, isReady: true)
        await model.settled()
        controller.apply(model.state)
        window.layoutIfNeeded()

        #expect(controller.projectionCacheCount == 28, "evicted turns should be pruned from projectionCache")
        let aboveIdxAfter = try #require(rowLayout.itemIDs().firstIndex(of: aboveGapRowID))
        let aboveTopAfter = try #require(timeline.layoutAttributesForItem(at: IndexPath(item: aboveIdxAfter, section: 0))).frame.minY - timeline.contentOffset.y
        #expect(abs(aboveTopAfter - aboveTopBefore) < 2, "aboveGap shifted by \(aboveTopAfter - aboveTopBefore) pt")

        // Memory warning and viewDidDisappear both clear projectionCache.
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(controller.projectionCacheCount == 0)

        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(entries: nextEntries, pending: [], older: .available, entriesRevision: 3),
            turns: nextTurns, precedingTurnEnd: nil, signals: signals, isReady: true)
        await model.settled()
        controller.apply(model.state)
        #expect(controller.projectionCacheCount > 0)

        controller.viewDidDisappear(false)
        #expect(controller.projectionCacheCount == 0)
    }
}
