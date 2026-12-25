import CoreGraphics
import Foundation
import Observation
import SwiftUI
import Synchronization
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
        for index in 1...1_000 {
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
        // 1,000 turns project to 3,000 entries without eviction; default browse eviction
        // bounds the browsed slice alongside the 1 MiB tail window (`tailWindow`).
        #expect(snapshot.transcript.entries.count <= 1_200)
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
        for idx in 0..<8 {
            entries.append(ChatEntry(
                id: ChatEntryID("tail-a-\(idx)"), sourceOffset: UInt64(405 + idx),
                content: .assistant(ChatAssistantMessage(text: "Live tail answer \(idx)\nLine 2\nLine 3"))))
        }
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
        #expect(controller.projectionCacheCount == 32)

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

        #expect(controller.projectionCacheCount == 30, "evicted turns should be pruned from projectionCache")
        let aboveIdxAfter = try #require(rowLayout.itemIDs().firstIndex(of: aboveGapRowID))
        let aboveTopAfter = try #require(timeline.layoutAttributesForItem(at: IndexPath(item: aboveIdxAfter, section: 0))).frame.minY - timeline.contentOffset.y
        #expect(abs(aboveTopAfter - aboveTopBefore) < 2, "aboveGap shifted by \(aboveTopAfter - aboveTopBefore) pt")

        // Memory warning and viewDidDisappear both clear projectionCache.
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(controller.projectionCacheCount == 0)

        model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(entries: nextEntries, pending: [], older: .reachedStart, entriesRevision: 3),
            turns: nextTurns, precedingTurnEnd: nil, signals: signals, isReady: true)
        await model.settled()
        controller.apply(model.state)
        #expect(controller.projectionCacheCount > 0)

        controller.viewDidDisappear(false)
        #expect(controller.projectionCacheCount == 0)
    }

    @Test func agyStepDecodeBoundsPayloadsAndSkipsUnusedCalls() throws {
        let giantThinking = String(repeating: "t", count: 80_000)
        let giantScript = String(repeating: "s", count: 80_000)
        let giantPrompt = String(repeating: "p", count: 80_000)
        let giantContent = String(repeating: "a\\n", count: 50_000)
        let giantOutput = String(repeating: "o", count: 120_000)

        let ephemeralJSON = #"{"step_index":0,"type":"EPHEMERAL_MESSAGE","status":"DONE","content":"\#(giantOutput)","thinking":"\#(giantThinking)"}"#
        let plannerJSON = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","thinking":"\#(giantThinking)","tool_calls":[{"name":"run_workflow","args":{"Description":"Audit","ScriptPath":"/tmp/audit.py","Script":"\#(giantScript)"}},{"name":"invoke_subagent","args":{"Role":"Reviewer","TypeName":"research","Prompt":"\#(giantPrompt)"}},{"name":"send_message","args":{"Recipient":"sub-1","Message":"\#(giantPrompt)"}},{"name":"swarm","args":{"action":"add","name":"worker-1","brief":"Own module X\n\#(giantPrompt)","tasks":["a","b"]}},{"name":"write_file","args":{"TargetFile":"/tmp/new.swift","Overwrite":true,"Content":"\#(giantContent)"}}]}"#
        let resultJSON = #"{"step_index":2,"type":"GENERIC","status":"DONE","content":"Command exited with code 0.\nCommand output:\n\#(giantOutput)"}"#

        let ephemeral = try #require(AgyStep.decode(ChatLine(offset: 0, data: Data(ephemeralJSON.utf8))))
        #expect(ephemeral.kind == .ephemeral)
        #expect(ephemeral.content == nil)
        #expect(ephemeral.thinking == nil)
        #expect(ephemeral.calls.isEmpty)

        let planner = try #require(AgyStep.decode(ChatLine(offset: 100, data: Data(plannerJSON.utf8))))
        #expect(planner.thinking?.utf8.count == AgyStep.thinkingContentCap)
        #expect(planner.calls.count == 5)
        #expect(planner.calls[0].args?["Description"]?.stringValue == "Audit")
        #expect(planner.calls[0].args?["Script"] == nil)
        #expect(planner.calls[1].args?["Role"]?.stringValue == "Reviewer")
        #expect(planner.calls[1].args?["Prompt"] == nil)
        #expect(planner.calls[2].args?["Recipient"]?.stringValue == "sub-1")
        #expect(planner.calls[2].args?["Message"] == nil)
        #expect(planner.calls[3].args?["name"]?.stringValue == "worker-1")
        #expect(planner.calls[3].args?["tasks"] == nil)
        #expect((planner.calls[3].args?["brief"]?.stringValue?.utf8.count ?? .max) <= AgyStep.toolSnippetCap)
        #expect(planner.calls[4].args?["TargetFile"]?.stringValue == "/tmp/new.swift")
        #expect(planner.calls[4].args?["Content"]?.stringValue?.utf8.count == AgyStep.toolFilePayloadCap)

        let result = try #require(AgyStep.decode(ChatLine(offset: 200, data: Data(resultJSON.utf8))))
        #expect(result.content?.utf8.count == AgyStep.toolResultContentCap)
    }

    @Test func agySwarmMemberTranscriptSummarizesWithoutRetainingHeavyPayloads() {
        var member = AgySwarmMemberTranscript()
        let bigThinking = "**Inspecting tests**\\n\\n" + String(repeating: "reasoning ", count: 6_000)
        let bigWrite = String(repeating: "code ", count: 10_000)
        let lines: [ChatLine] = [
            ChatLine(offset: 0, data: Data(#"{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nFix bug\n</USER_REQUEST>"}"#.utf8)),
            ChatLine(offset: 1, data: Data(#"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","thinking":"\#(bigThinking)"}"#.utf8)),
            ChatLine(offset: 2, data: Data(#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"write_file","args":{"Path":"/repo/Foo.swift","Content":"\#(bigWrite)"}}]}"#.utf8)),
            ChatLine(offset: 3, data: Data(#"{"step_index":3,"type":"GENERIC","status":"DONE","content":"Written"}"#.utf8)),
            // Duplicate step index 2 must be skipped by the contiguous watermark.
            ChatLine(offset: 4, data: Data(#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"swarm_wait"}]}"#.utf8)),
        ]
        member.apply(lines)
        #expect(member.steps == 4)
        #expect(member.activity == "Write Foo.swift")
        #expect(!member.isTurnEnded)

        member.apply([
            ChatLine(offset: 5, data: Data(#"{"step_index":4,"type":"PLANNER_RESPONSE","status":"DONE","thinking":"\#(bigThinking)"}"#.utf8)),
        ])
        #expect(member.activity == "Inspecting tests")
        #expect(member.isTurnEnded)

        let cleanSingle = "All unit tests passed"
        #expect(AgySwarmSnapshot.BoardMessage.singleLine(cleanSingle, limit: 600) == cleanSingle)
    }

    @Test func codexDecodeSkipsUnusedBlobsAndBoundsReasoningAndCommandTitles() {
        let giantReasoning = String(repeating: "r", count: 50_000)
        let giantCmd = String(repeating: "x", count: 20_000)
        let giantDiff = (0..<10).map { "+\($0) added line" }.joined(separator: "\\n")

        let reasoningLine = ChatLine(
            offset: 100,
            data: Data(#"{"ordinal":1,"type":"event_msg","payload":{"type":"item_completed","turn_id":"t1","item":{"type":"Reasoning","id":"rs1","summary_text":["\#(giantReasoning)"],"encrypted_content":"\#(giantReasoning)"}}}"#.utf8))
        let normalExec = ChatLine(
            offset: 200,
            data: Data(#"{"ordinal":2,"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"echo hi\"}","call_id":"c1","internal_chat_message_metadata_passthrough":{"turn_id":"t1"}}}"#.utf8))
        let escalatedExec = ChatLine(
            offset: 300,
            data: Data(#"{"ordinal":3,"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"\#(giantCmd)\",\"sandbox_permissions\":\"require_escalated\"}","call_id":"c2","internal_chat_message_metadata_passthrough":{"turn_id":"t1"}}}"#.utf8))
        let fileChangeLine = ChatLine(
            offset: 400,
            data: Data(#"{"ordinal":4,"type":"event_msg","payload":{"type":"item_completed","turn_id":"t1","item":{"type":"FileChange","id":"fc1","status":"completed","changes":{"a.swift":{"type":"add","content":"\#(giantDiff)"}}}}}"#.utf8))

        let ctx = CodexRecordDecoder.Context(dialect: .paginated, cwd: "/repo")
        let reasoningOutcome = CodexRecordDecoder.decode(
            reasoningLine, as: CodexLineClassifier.classify(reasoningLine.data), in: ctx)
        guard case .item("t1", let item) = reasoningOutcome.record,
            case .reasoning(let cappedReasoning, _) = item.content
        else {
            Issue.record("expected bounded reasoning item")
            return
        }
        #expect(cappedReasoning.utf8.count == CodexRecordDecoder.reasoningContentCap)

        let normalExecOutcome = CodexRecordDecoder.decode(
            normalExec, as: CodexLineClassifier.classify(normalExec.data), in: ctx)
        #expect(normalExecOutcome == .accepted)

        let escalatedOutcome = CodexRecordDecoder.decode(
            escalatedExec, as: CodexLineClassifier.classify(escalatedExec.data), in: ctx)
        guard case .execApproval("t1", "c2", let cmd) = escalatedOutcome.record else {
            Issue.record("expected execApproval record")
            return
        }
        #expect(cmd.utf8.count == CodexRecordDecoder.commandTitleCap)

        let fileOutcome = CodexRecordDecoder.decode(
            fileChangeLine, as: CodexLineClassifier.classify(fileChangeLine.data), in: ctx)
        guard case .item("t1", let fcItem) = fileOutcome.record,
            case .tool(let snapshot) = fcItem.content
        else {
            Issue.record("expected file change snapshot")
            return
        }
        #expect(snapshot.kind == .fileWrite)
        #expect(snapshot.diff?.added == 10)

        let legacyCtx = CodexRecordDecoder.Context(dialect: .legacy, cwd: "/repo")
        let legacyReasoning = ChatLine(
            offset: 500,
            data: Data(#"{"type":"event_msg","payload":{"type":"agent_reasoning","text":"\#(giantReasoning)"}}"#.utf8))
        let legacyOutcome = CodexRecordDecoder.decode(
            legacyReasoning, as: CodexLineClassifier.classify(legacyReasoning.data), in: legacyCtx)
        guard case .reasoning(let legacyText) = legacyOutcome.record else {
            Issue.record("expected bounded legacy reasoning")
            return
        }
        #expect(legacyText.utf8.count == CodexRecordDecoder.reasoningContentCap)
    }

    @Test func markdownRenderCacheSurvivesHiddenChatCleanupAndClearsOnMemoryWarning() {
        let bounded = ChatMarkdownRenderCache(maximumEntries: 3, observesMemoryWarning: false)
        let font = Font.body
        let codeFont = Font.footnote.monospaced()
        let tint = Color.blue
        _ = bounded.renderedText(AttributedString("`one`"), in: font, opensImages: false, inlineCode: codeFont, tint: tint)
        _ = bounded.renderedText(AttributedString("`two`"), in: font, opensImages: false, inlineCode: codeFont, tint: tint)
        _ = bounded.renderedText(AttributedString("`three`"), in: font, opensImages: false, inlineCode: codeFont, tint: tint)
        // Touch `one` so `two` becomes least recently used.
        _ = bounded.renderedText(AttributedString("`one`"), in: font, opensImages: false, inlineCode: codeFont, tint: tint)
        _ = bounded.renderedText(AttributedString("`four`"), in: font, opensImages: false, inlineCode: codeFont, tint: tint)
        #expect(bounded.count == 3)

        bounded.removeAll()
        #expect(bounded.count == 0)

        ChatMarkdownRenderCache.shared.removeAll()
        for index in 0..<(ChatMarkdownRenderCache.defaultMaximumEntries + 25) {
            _ = ChatMarkdownView.text(
                AttributedString("Paragraph `code_\(index)` **bold**"),
                in: font,
                opensImages: false,
                inlineCode: codeFont,
                tint: tint)
        }
        #expect(ChatMarkdownRenderCache.shared.count == ChatMarkdownRenderCache.defaultMaximumEntries)

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(ChatMarkdownRenderCache.shared.count == 0)

        _ = ChatMarkdownView.text(
            AttributedString("Reloaded `snippet`"),
            in: font,
            opensImages: false,
            inlineCode: codeFont,
            tint: tint)
        #expect(ChatMarkdownRenderCache.shared.count == 1)

        let controller = ChatTimelineController(actions: ChatTimelineActions())
        controller.viewDidDisappear(false)
        #expect(ChatMarkdownRenderCache.shared.count == 1)

        let hostID = UUID()
        let agent = Agent(
            terminalID: "terminal", kind: "grok", title: "Task", status: .idle,
            workspaceID: "work", tabID: "tab", paneID: "pane", cwd: "/work", revision: 1)
        let hidden = AgentChatStore(
            agentID: .init(hostID: hostID, paneID: agent.paneID), agent: agent, program: .grok,
            source: AgentChatSource(
                hostID: hostID, socketLocation: .defaultSession, files: VirtualHostFiles().hostFiles(),
                agentInfo: { agent }, cache: VolatileChatTranscriptCache(), adapter: .grok))
        hidden.shedInactiveMemory()
        hidden.end()
        #expect(ChatMarkdownRenderCache.shared.count == 1)

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(ChatMarkdownRenderCache.shared.count == 0)
    }

    @Test func timelineLayoutBoundsMeasuredHeightCacheOverflow() {
        let layout = ChatTimelineLayout(maximumMeasuredEntries: 4)
        var saved: [ChatRowID: ChatMeasuredHeight] = [:]
        for index in 0..<6 {
            let id = ChatRowID.entry(ChatEntryID("row-\(index)"))
            saved[id] = ChatMeasuredHeight(height: 44, width: 390, contentSizeCategory: "default", revision: index)
        }
        layout.seedMeasurements(saved)
        #expect(layout.measuredCount == 4)

        let kept = Set([ChatRowID.entry(ChatEntryID("row-5"))])
        layout.forgetMeasurements(keeping: kept)
        #expect(layout.measuredCount <= 1)
    }

    @Test func identicalConsoleSnapshotsSkipRedundantRebuildAndSwitcherChurn() async throws {
        let host = Host.fixture()
        let agentInfo = AgentInfo(
            agentStatus: .working, focused: true, paneID: "w1:p1", revision: 1,
            tabID: "w1:t1", terminalID: "term-1", workspaceID: "w1", agent: "claude")
        let paneInfo = PaneInfo(
            agentStatus: .working, focused: true, paneID: "w1:p1", revision: 1,
            tabID: "w1:t1", terminalID: "term-1", workspaceID: "w1")
        let snapshot = SessionSnapshot(
            agents: [agentInfo], layouts: [], panes: [paneInfo],
            protocolVersion: 17, tabs: [], version: "0.7.5-fake",
            workspaces: [.fixture(workspaceID: "w1", label: "Proj")])
        let transport = ScriptedTransport(snapshot: snapshot)
        let store = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            prefetchesProcessBoundChats: false,
            makeSession: { _, subscriptions in
                EventsSession(
                    subscriptions: subscriptions,
                    connect: { transport },
                    reconnectPolicy: ReconnectPolicy(
                        initialDelay: .milliseconds(10), multiplier: 2, maxDelay: .milliseconds(50)),
                    keepalive: nil)
            })
        defer { store.setHosts([]) }

        store.setHosts([host])
        await store.resume()
        let clock = ContinuousClock()
        let connectedDeadline = clock.now + .seconds(5)
        while store.agents.count != 1 || store.hostsAwaitingSnapshot.contains(host.id), clock.now < connectedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(store.agents.count == 1)
        try await transport.waitForLiveSubscription(containing: [.pane(.agentStatusChanged, paneID: "w1:p1")])
        while await transport.snapshotFetchCount < 2, clock.now < connectedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        var stableRebuilds = store.rebuildCountForTesting
        let settleDeadline = clock.now + .seconds(2)
        while clock.now < settleDeadline {
            try await Task.sleep(for: .milliseconds(40))
            if store.rebuildCountForTesting == stableRebuilds { break }
            stableRebuilds = store.rebuildCountForTesting
        }

        let rebuildsBefore = store.rebuildCountForTesting
        let publicationsBefore = store.chatDisplayPublicationCount
        let observedChurn = Mutex(false)
        withObservationTracking {
            _ = store.agents
            _ = store.chatDisplayAgents
            _ = store.switcherAgents
        } onChange: {
            observedChurn.withLock { $0 = true }
        }

        // Emitting identical status updates triggers HostConsoleProjection.onChange,
        // which ConsoleStore must deduplicate without rebuilding or churning arrays.
        for _ in 0..<5 {
            _ = await transport.emit(.agentStatusChanged(paneID: "w1:p1", status: .working))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(store.rebuildCountForTesting == rebuildsBefore)
        #expect(store.chatDisplayPublicationCount == publicationsBefore)
        #expect(!observedChurn.withLock { $0 })

        // An actual status change must still rebuild and publish normally.
        _ = await transport.emit(.agentStatusChanged(paneID: "w1:p1", status: .done))
        let updateDeadline = clock.now + .seconds(5)
        while store.agents.first?.agent.status != .done, clock.now < updateDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.agents.first?.agent.status == .done)
        #expect(store.rebuildCountForTesting == rebuildsBefore + 1)
        #expect(observedChurn.withLock { $0 })
    }

    @Test func agySwarmFollowerProjectedIncrementalBoardAndOverviewReuse() async throws {
        let root = "/home/dev/.gemini/antigravity-cli"
        let coordinatorID = "48193a76-cd29-4463-9c08-1cf07508f016"
        let workerID = "83ccc706-d98a-4c67-86d0-94f0b02dede6"
        let members: [ProjectedSwarmMember] = [
            ProjectedSwarmMember(
                name: "coordinator", conversationId: coordinatorID, role: "coordinator",
                model: "opus", workspaceMode: "inherit", wakeMode: "anything", status: "waiting",
                isKilled: nil, isStuck: nil, steps: nil, posts: nil, unread: nil,
                lastReadSeq: nil, lastPostSeq: nil, activity: nil, failure: nil, channels: nil, updatedAt: nil),
            ProjectedSwarmMember(
                name: "worker-1", conversationId: workerID, role: "worker",
                model: "flash", workspaceMode: "share", wakeMode: "mentions", status: "working",
                isKilled: nil, isStuck: nil, steps: nil, posts: nil, unread: nil,
                lastReadSeq: nil, lastPostSeq: nil, activity: "Running checks", failure: nil, channels: nil, updatedAt: nil),
        ]
        let overviewJSON: JSONValue = .object([
            "as_of_seq": .number(2),
            "headline": .string("Phase 1 verification"),
            "phase": .object(["label": .string("Verify"), "index": .number(2), "total": .number(3)]),
        ])
        let responses = Mutex<[ProjectedSwarmResponse]>([
            ProjectedSwarmResponse(
                title: "Perf Swarm", rev: 1, reset: true, head: 2, members: members,
                posts: [
                    ProjectedSwarmPost(seq: 1, rev: 1, agent: "coordinator", text: "@worker-1 start", time: "2026-12-03 10:00:00", kind: "brief", channel: "main", isControl: nil, control: nil),
                    ProjectedSwarmPost(seq: 2, rev: 1, agent: "worker-1", text: "@coordinator working", time: "2026-12-03 10:00:05", kind: nil, channel: "main", isControl: nil, control: nil),
                ],
                overview: overviewJSON),
            ProjectedSwarmResponse(
                title: "Perf Swarm", rev: 2, reset: false, head: 3, members: members,
                posts: [
                    ProjectedSwarmPost(seq: 3, rev: 2, agent: "worker-1", text: "@coordinator [done] finished", time: "2026-12-03 10:00:10", kind: nil, channel: "main", isControl: nil, control: nil),
                ],
                overview: overviewJSON),
            ProjectedSwarmResponse(
                title: "Perf Swarm", rev: 2, reset: false, head: 3, members: members,
                posts: [],
                overview: overviewJSON),
        ])

        var follower = AgySwarmFollower()
        let fetcher: @Sendable (String, Int) async throws -> ProjectedSwarmResponse? = { _, _ in
            responses.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
        let files = VirtualHostFiles().hostFiles()
        let now = Date(timeIntervalSince1970: 1_796_310_000)

        let first = try #require(await follower.poll(
            root: root, coordinatorID: coordinatorID, hasSwarmHint: true, files: files, at: now,
            isCancellation: { $0 is CancellationError }, projectedSwarm: fetcher))
        #expect(first.boardPosts.count == 2)
        #expect(first.overview?.headline == "Phase 1 verification")
        #expect(first.overview?.phase?.index == 2)

        let second = try #require(await follower.poll(
            root: root, coordinatorID: coordinatorID, hasSwarmHint: true, files: files, at: now.addingTimeInterval(1),
            isCancellation: { $0 is CancellationError }, projectedSwarm: fetcher))
        #expect(second.boardPosts.count == 3)
        #expect(second.boardPosts.last?.seq == 3)
        #expect(second.boardPosts.last?.isMarkedDone == true)
        #expect(second.members.first(where: { $0.name == "worker-1" })?.posts == 2)

        let third = try #require(await follower.poll(
            root: root, coordinatorID: coordinatorID, hasSwarmHint: true, files: files, at: now.addingTimeInterval(2),
            isCancellation: { $0 is CancellationError }, projectedSwarm: fetcher))
        #expect(third == second)
    }

    @Test func agyStepDecodeBoundsLongErrorPayload() throws {
        let giantError = String(repeating: "e", count: 100_000)
        let errorJSON = #"{"step_index":0,"type":"ERROR_MESSAGE","status":"ERROR","error":"\#(giantError)"}"#
        let step = try #require(AgyStep.decode(ChatLine(offset: 0, data: Data(errorJSON.utf8))))
        #expect(step.error?.utf8.count == AgyStep.noticeContentCap)
    }

    @Test func markdownNativeBlockCacheAndReasoningCacheUseLRUEvictionWithoutWipeCliff() async throws {
        let typography = ChatMarkdownNativeTypography(
            size: .large,
            percent: 100,
            reading: .inherited,
            chatFont: .system,
            colorScheme: .dark,
            density: AgentDisplayDensity.defaultValue,
            themeColors: .system,
            displayScale: 2,
            isMuted: false,
            usesFootnoteScale: false,
            nextLineGap: 2,
            blankLineGap: 10,
            aboveHeadingGap: 14,
            belowHeadingGap: 6,
            standardIndent: 16,
            minimumColumnWidth: 72)
        let fonts = ChatMarkdownNativeFontPack(typography: typography)
        let renderCache = ChatMarkdownRenderCache(
            maximumEntries: 4,
            maximumNativeBlockEntries: 3,
            observesMemoryWarning: false)

        let keys = (1...4).map {
            ChatMarkdownRenderCache.NativeBlockKey(blockID: UInt64($0), styleKey: typography.styleKey, isQuoted: false)
        }
        let sampleBlock = try #require(ChatMarkdown.blocks(from: "Sample paragraph").first)
        let buildBlock: () -> ChatMarkdownNativePreparedBlock = {
            ChatMarkdownNativePreparedBlock.build(from: sampleBlock, fonts: fonts)
        }

        _ = renderCache.nativePreparedBlock(for: keys[0], builder: buildBlock)
        _ = renderCache.nativePreparedBlock(for: keys[1], builder: buildBlock)
        _ = renderCache.nativePreparedBlock(for: keys[2], builder: buildBlock)
        // Touch key[0] so key[1] becomes the least recently used entry.
        _ = renderCache.nativePreparedBlock(for: keys[0], builder: buildBlock)
        _ = renderCache.nativePreparedBlock(for: keys[3], builder: buildBlock)

        #expect(renderCache.nativeBlockCount == 3)
        #expect(renderCache.hasNativePreparedBlock(for: keys[0]))
        #expect(!renderCache.hasNativePreparedBlock(for: keys[1]))
        #expect(renderCache.hasNativePreparedBlock(for: keys[2]))
        #expect(renderCache.hasNativePreparedBlock(for: keys[3]))

        let reasoningCache = ChatReasoningMarkdownCache(
            maximumEntries: 3,
            maximumSourceBytes: 1_024,
            observesMemoryWarning: false)
        _ = await reasoningCache.blocks(for: "First reasoning step")
        _ = await reasoningCache.blocks(for: "Second reasoning step")
        _ = await reasoningCache.blocks(for: "Third reasoning step")
        // Touch first so second becomes LRU.
        #expect(reasoningCache.cachedBlocks(for: "First reasoning step") != nil)
        _ = await reasoningCache.blocks(for: "Fourth reasoning step")

        #expect(reasoningCache.count == 3)
        #expect(reasoningCache.cachedBlocks(for: "First reasoning step") != nil)
        #expect(reasoningCache.cachedBlocks(for: "Second reasoning step") == nil)
        #expect(reasoningCache.cachedBlocks(for: "Third reasoning step") != nil)
        #expect(reasoningCache.cachedBlocks(for: "Fourth reasoning step") != nil)

        // Byte-pressure eviction well below entry cap (maximumEntries: 100, maximumSourceBytes: 300).
        let byteBudgetCache = ChatReasoningMarkdownCache(
            maximumEntries: 100,
            maximumSourceBytes: 300,
            observesMemoryWarning: false)
        let s1 = "1:" + String(repeating: "a", count: 98) // 100 bytes
        let s2 = "2:" + String(repeating: "b", count: 98) // 100 bytes
        let s3 = "3:" + String(repeating: "c", count: 98) // 100 bytes
        let s4 = "4:" + String(repeating: "d", count: 148) // 150 bytes
        _ = await byteBudgetCache.blocks(for: s1)
        _ = await byteBudgetCache.blocks(for: s2)
        _ = await byteBudgetCache.blocks(for: s3)
        #expect(byteBudgetCache.count == 3)
        // Touch s1 so s2, then s3 are evicted to make room for 150-byte s4 (100 + 150 = 250 <= 300).
        #expect(byteBudgetCache.cachedBlocks(for: s1) != nil)
        _ = await byteBudgetCache.blocks(for: s4)
        #expect(byteBudgetCache.count == 2)
        #expect(byteBudgetCache.cachedBlocks(for: s1) != nil)
        #expect(byteBudgetCache.cachedBlocks(for: s4) != nil)
        #expect(byteBudgetCache.cachedBlocks(for: s2) == nil)
        #expect(byteBudgetCache.cachedBlocks(for: s3) == nil)
    }

    @Test func noticeMarkdownCellReuseShowsReplacementFallbackImmediately() async throws {
        ChatReasoningMarkdownCache.shared.clear()
        let oldDetail = "[old notice](https://example.org)"
        let replacementDetail = String(repeating: "replacement ", count: 12) + "https://example.com"
        // Prime cache for oldDetail only; replacementDetail stays uncached.
        _ = await ChatReasoningMarkdownCache.shared.blocks(for: oldDetail)

        let oldRow = ChatRow(
            id: .entry(ChatEntryID("notice-old")),
            content: .notice(ChatNotice(kind: .system, title: "Notice", detail: oldDetail)),
            revision: 1,
            topSpacing: 8)
        let newRow = ChatRow(
            id: .entry(ChatEntryID("notice-new")),
            content: .notice(ChatNotice(kind: .system, title: "Notice", detail: replacementDetail)),
            revision: 2,
            topSpacing: 8)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let hostVC = UIViewController()
        window.rootViewController = hostVC
        window.isHidden = false
        defer { window.isHidden = true }

        let actions = ChatRowActions(
            toggle: { _ in }, loadOlder: {}, copy: { _ in }, selectText: { _ in }, missingOutputText: "")
        let reusedCell = UICollectionViewCell(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
        hostVC.view.addSubview(reusedCell)
        reusedCell.contentConfiguration = UIHostingConfiguration {
            ChatRowView(row: oldRow, isExpanded: false, actions: actions)
        }
        .margins(.all, 0)
        .minSize(width: 0, height: 0)
        window.layoutIfNeeded()
        let oldSize = reusedCell.contentView.systemLayoutSizeFitting(
            CGSize(width: 390, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel)

        // Reconfigure the same cell with the longer uncached replacement notice.
        reusedCell.contentConfiguration = UIHostingConfiguration {
            ChatRowView(row: newRow, isExpanded: false, actions: actions)
        }
        .margins(.all, 0)
        .minSize(width: 0, height: 0)
        window.layoutIfNeeded()
        let reusedNewSize = reusedCell.contentView.systemLayoutSizeFitting(
            CGSize(width: 390, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel)

        let freshCell = UICollectionViewCell(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
        hostVC.view.addSubview(freshCell)
        freshCell.contentConfiguration = UIHostingConfiguration {
            ChatRowView(row: newRow, isExpanded: false, actions: actions)
        }
        .margins(.all, 0)
        .minSize(width: 0, height: 0)
        window.layoutIfNeeded()
        let freshNewSize = freshCell.contentView.systemLayoutSizeFitting(
            CGSize(width: 390, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel)

        #expect(reusedNewSize.height > oldSize.height + 15)
        #expect(abs(reusedNewSize.height - freshNewSize.height) < 2)
    }
}
