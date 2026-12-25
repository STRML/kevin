import Foundation
import Testing

@testable import Heeler

@Suite("Transcript differential properties")
struct TranscriptDifferentialPropertyTests {
    private static let activities: [ChatAgentActivity] = [.idle, .working, .blocked, .unknown]

    // MARK: Synthesized transcripts

    private static func json(_ record: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys) else { return "{" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func text(_ rng: inout SeededSplitMix64) -> String {
        rng.nextBool(probability: 0.2)
            ? "x" + rng.string(from: PropertyAlphabet.jsonHostile, count: 1...12) : rng.words(1...8)
    }

    private static func frame(_ lines: [String]) -> [ChatLine] {
        JSONLLineFramer.lines(in: Data(lines.map { $0 + "\n" }.joined().utf8))
    }

    private static func claudeRecord(
        _ serial: Int, id: String, parent: String?, _ fields: [String: Any]
    ) -> [String: Any] {
        let base: [String: Any] = [
            "uuid": id, "parentUuid": parent ?? NSNull(), "sessionId": "s1",
            "timestamp": "2026-10-06T00:\(String(format: "%02d", serial / 60 % 60)):\(String(format: "%02d", serial % 60)).000Z",
        ]
        return base.merging(fields) { $1 }
    }

    private static func claudeAssistant(_ serial: Int, _ block: [String: Any]) -> [String: Any] {
        [
            "type": "assistant",
            "message": [
                "id": "m\(serial / 3)", "role": "assistant", "model": "model-\(serial % 2)", "content": [block],
                "usage": ["input_tokens": serial, "output_tokens": 1],
            ],
        ]
    }

    private static func claudeLines(_ rng: inout SeededSplitMix64) -> [ChatLine] {
        var lines: [String] = []
        var chain: [String] = []
        var openCall: String?
        for serial in 1...rng.nextInt(in: 5...45) {
            let parent = rng.nextBool(probability: 0.08) && !chain.isEmpty ? rng.pick(from: chain) : chain.last
            var fields: [String: Any]
            switch rng.nextInt(in: 0...12) {
            case 0...2:
                fields = [
                    "type": "user", "message": ["role": "user", "content": text(&rng)], "promptSource": "typed",
                    "origin": ["kind": "human"],
                ]
            case 3...5: fields = claudeAssistant(serial, ["type": "text", "text": text(&rng)])
            case 6...7:
                openCall = "call\(serial)"
                fields = claudeAssistant(
                    serial, ["type": "tool_use", "id": "call\(serial)", "name": "Bash", "input": ["command": rng.words(1...3)]])
            case 8:
                guard let call = openCall else { continue }
                openCall = nil
                fields = [
                    "type": "user",
                    "message": [
                        "role": "user",
                        "content": [["type": "tool_result", "tool_use_id": call, "content": text(&rng), "is_error": rng.nextBool()]],
                    ],
                ]
            case 9: fields = ["type": "system", "subtype": "turn_duration", "durationMs": serial * 100]
            default:
                lines.append(claudeMetadata(&rng))
                continue
            }
            if let rewritten = chain.last, rng.nextBool(probability: 0.08) {
                lines.append(json(claudeRecord(serial, id: rewritten, parent: chain.dropLast().last, fields)))
                continue
            }
            lines.append(json(claudeRecord(serial, id: "u\(serial)", parent: parent, fields)))
            chain.append("u\(serial)")
        }
        return frame(lines)
    }

    private static func claudeMetadata(_ rng: inout SeededSplitMix64) -> String {
        switch rng.nextInt(in: 0...5) {
        case 0: json(["type": "queue-operation", "operation": "enqueue", "content": rng.words(1...3), "sessionId": "s1"])
        case 1: json(["type": "queue-operation", "operation": "remove", "sessionId": "s1"])
        case 2: json(["type": "custom-title", "customTitle": rng.words(1...3), "sessionId": "s1"])
        case 3: json(["type": "permission-mode", "permissionMode": rng.pick(from: ["plan", "default"]), "sessionId": "s1"])
        case 4: json(["type": "future-record", "value": 1])
        default: #"{"type":"user","uuid":"torn"#
        }
    }

    private static func piLines(_ rng: inout SeededSplitMix64) -> [ChatLine] {
        var lines = [json(["type": "session", "version": 3, "id": "s1", "cwd": "/work"])]
        var chain: [String] = []
        var openCall: String?
        for serial in 1...rng.nextInt(in: 5...45) {
            let parent = rng.nextBool(probability: 0.08) && !chain.isEmpty ? rng.pick(from: chain) : chain.last
            var record: [String: Any] = ["type": "message", "id": "p\(serial)", "parentId": parent ?? NSNull()]
            switch rng.nextInt(in: 0...10) {
            case 0...2: record["message"] = ["role": "user", "content": text(&rng)]
            case 3...5:
                record["message"] = [
                    "role": "assistant", "content": [["type": "text", "text": text(&rng)]], "stopReason": "stop",
                ]
            case 6:
                openCall = "call\(serial)"
                record["message"] = [
                    "role": "assistant", "stopReason": "toolUse",
                    "content": [["type": "toolCall", "id": "call\(serial)", "name": "bash", "arguments": ["command": "ls"]]],
                ]
            case 7:
                guard let call = openCall else { continue }
                openCall = nil
                record["message"] = [
                    "role": "toolResult", "toolCallId": call, "toolName": "bash", "isError": rng.nextBool(),
                    "content": [["type": "text", "text": text(&rng)]],
                ]
            case 8:
                record["type"] = "compaction"
                record["summary"] = rng.words(1...4)
                record["firstKeptEntryId"] = parent ?? "p0"
            case 9:
                record["type"] = "model_usage"
                record["activeLeafId"] = parent ?? NSNull()
            default:
                lines.append(#"{"type":"message","id":"torn"#)
                continue
            }
            lines.append(json(record))
            if record["type"] as? String != "model_usage" { chain.append("p\(serial)") }
        }
        return frame(lines)
    }

    private static func codexLines(_ rng: inout SeededSplitMix64) -> [ChatLine] {
        rng.nextBool() ? paginatedCodexLines(&rng) : legacyCodexLines(&rng)
    }

    private static func paginatedCodexLines(_ rng: inout SeededSplitMix64) -> [ChatLine] {
        var builder = CodexRolloutBuilder(.paginated)
        for turn in 1...rng.nextInt(in: 1...6) {
            let turnID = "turn\(turn)"
            builder.turnStarted(turnID)
            builder.userMessage(turnID, id: "user\(turn)", text: text(&rng))
            for item in 0..<rng.nextInt(in: 0...6) {
                let id = "item\(turn)-\(item)"
                switch rng.nextInt(in: 0...5) {
                case 0...1: builder.agentMessage(turnID, id: id, text: text(&rng))
                case 2...3:
                    builder.command(turnID, id: id, argv: ["ls", "-la"], exitCode: rng.nextInt(in: 0...1), output: text(&rng))
                case 4: builder.compaction(turnID, id: id)
                default: builder.raw(#"{"timestamp":"2026-10-06T00"#)
                }
            }
            switch rng.nextInt(in: 0...3) {
            case 0: builder.turnAborted(turnID)
            case 1: builder.turnComplete(turnID, error: rng.words(1...3))
            case 2: builder.turnComplete(turnID)
            default: builder.tokenUsage()
            }
        }
        return builder.chatLines
    }

    private static func legacyCodexLines(_ rng: inout SeededSplitMix64) -> [ChatLine] {
        var builder = CodexRolloutBuilder(.legacy)
        for serial in 1...rng.nextInt(in: 4...40) {
            switch rng.nextInt(in: 0...8) {
            case 0...1: builder.legacyUser(text(&rng))
            case 2...4: builder.legacyAgent(text(&rng))
            case 5: builder.legacyReasoning(rng.words(1...4))
            case 6...7:
                builder.legacyCall("shell", callID: "call\(serial)", arguments: ["command": ["ls"]])
                if rng.nextBool() { builder.legacyOutput(callID: "call\(serial)", output: text(&rng)) }
            default: builder.rolledBack(1)
            }
        }
        return builder.chatLines
    }

    // MARK: Oracle

    /// `make` opens a reducer the way the follower does before it feeds a
    /// window; `lines` is the file's head line.
    private struct Subject<Reducer: ChatTranscriptReducer> {
        let lines: [ChatLine]
        let run: PropertyRun
        let make: (ChatLine) -> Reducer

        func open() -> Reducer { make(lines[0]) }

        func fed(_ window: ArraySlice<ChatLine>) -> Reducer {
            var reducer = open()
            reducer.append(Array(window))
            return reducer
        }

        /// `reducer` must project what a new reducer fed `window` at once does.
        func requireEqual(_ reducer: Reducer, _ window: Range<Int>, _ label: String) throws {
            let oracle = fed(lines[window])
            for activity in TranscriptDifferentialPropertyTests.activities {
                let context = ChatProjectionContext(windowStart: lines[window.lowerBound].offset, activity: activity)
                let (actual, expected) = (reducer.transcript(context), oracle.transcript(context))
                try run.require(
                    actual == expected,
                    "\(label) over \(window) while \(activity): \(actual.entries.map(\.id)) for \(expected.entries.map(\.id)), "
                        + "diagnostics \(actual.diagnostics) for \(expected.diagnostics)")
            }
        }

        func streamsLineByLine(_ rng: inout SeededSplitMix64) throws {
            var reducer = open()
            for (index, line) in lines.enumerated() {
                reducer.append([line])
                guard rng.nextBool(probability: 0.4) else { continue }
                try requireEqual(reducer, 0..<(index + 1), "streaming")
            }
            try requireEqual(reducer, 0..<lines.count, "streamed")
        }

        func pagesFromTheTail(_ rng: inout SeededSplitMix64) throws {
            var start = rng.nextInt(in: 0...(lines.count - 1))
            var end = rng.nextInt(in: (start + 1)...lines.count)
            var reducer = fed(lines[start..<end])
            while start > 0 || end < lines.count {
                if start > 0, end == lines.count || rng.nextBool() {
                    let next = rng.nextInt(in: 0...(start - 1))
                    reducer.prepend(Array(lines[next..<start]))
                    start = next
                } else {
                    let next = rng.nextInt(in: (end + 1)...lines.count)
                    reducer.append(Array(lines[end..<next]))
                    end = next
                }
                try requireEqual(reducer, start..<end, "paging")
            }
        }

        func ignoresResentLines(_ rng: inout SeededSplitMix64) throws {
            var reducer = open()
            var end = 0
            while end < lines.count {
                let next = rng.nextInt(in: (end + 1)...lines.count)
                reducer.append(Array(lines[rng.nextInt(in: 0...end)..<next]))
                end = next
                try requireEqual(reducer, 0..<end, "resending")
            }
        }

        func recoversFromDrops(_ rng: inout SeededSplitMix64) throws {
            var reducer = fed(lines[...])
            for _ in 0..<4 {
                let cut = rng.nextInt(in: 0...(lines.count - 1))
                if rng.nextBool() {
                    reducer.drop(before: lines[cut].offset)
                    _ = reducer.transcript(ChatProjectionContext(windowStart: lines[cut].offset, activity: .working))
                    reducer.prepend(Array(lines[..<cut]))
                } else {
                    reducer.drop(from: lines[cut].offset)
                    _ = reducer.transcript(ChatProjectionContext(activity: .working))
                    reducer.append(Array(lines[cut...]))
                }
                try requireEqual(reducer, 0..<lines.count, "dropping at \(cut) and feeding again")
            }
        }

        func dropLeavesNoTrace(_ rng: inout SeededSplitMix64) throws {
            var reducer = fed(lines[...])
            var end = lines.count
            while end > 1 {
                end = max(1, end - rng.nextInt(in: 1...3))
                reducer.drop(from: lines[end].offset)
                try requireEqual(reducer, 0..<end, "dropping the tail")
            }
        }
    }

    @Test("Claude records converge however they are fed", arguments: UInt64(1)...40)
    func claudeFeedsConverge(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        let lines = Self.claudeLines(&rng)
        guard lines.count > 1 else { return }
        let subject = Subject(lines: lines, run: PropertyRun(seed: seed)) { _ in ClaudeTranscriptReducer(role: .main) }
        try subject.streamsLineByLine(&rng)
        try subject.pagesFromTheTail(&rng)
        try subject.ignoresResentLines(&rng)
        try subject.recoversFromDrops(&rng)
    }

    @Test("Codex rollouts converge however they are fed", arguments: UInt64(1)...40)
    func codexFeedsConverge(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        let lines = Self.codexLines(&rng)
        let subject = Subject(lines: lines, run: PropertyRun(seed: seed)) { head in
            var reducer = CodexRolloutReducer(rolloutID: "rollout")
            reducer.setSessionMeta(head)
            return reducer
        }
        try subject.streamsLineByLine(&rng)
        try subject.pagesFromTheTail(&rng)
        try subject.ignoresResentLines(&rng)
    }

    @Test("Pi sessions converge however they are fed", arguments: UInt64(1)...40)
    func piFeedsConverge(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        let lines = Self.piLines(&rng)
        let program: ChatProgram = rng.nextBool() ? .pi : .omp
        let subject = Subject(lines: lines, run: PropertyRun(seed: seed)) { _ in PiTranscriptReducer(program: program) }
        try subject.streamsLineByLine(&rng)
        try subject.pagesFromTheTail(&rng)
        try subject.ignoresResentLines(&rng)
        try subject.recoversFromDrops(&rng)
        try subject.dropLeavesNoTrace(&rng)
    }

    // MARK: Cache

    private struct CacheRig {
        let root: URL
        let cache: FileChatTranscriptCache

        init() {
            root = FileManager.default.temporaryDirectory
                .appending(path: "TranscriptDifferential-\(UUID().uuidString)", directoryHint: .isDirectory)
            cache = FileChatTranscriptCache(root: root, knownHosts: InMemoryKnownHostsStore())
        }

        func sidecar(_ key: ChatCacheKey) -> URL {
            root.appending(path: "v1/\(key.hostID.uuidString.lowercased())/\(key.storageName).delta.ndjson")
        }

        func sidecarSize(_ key: ChatCacheKey) -> Int {
            (try? Data(contentsOf: sidecar(key)))?.count ?? 0
        }

        func tearLastRecord(_ key: ChatCacheKey, dropping count: Int) throws {
            let data = try Data(contentsOf: sidecar(key))
            try data.dropLast(count).write(to: sidecar(key))
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func document() -> ChatCacheDocument {
        ChatCacheDocument(
            key: ChatCacheKey(
                hostID: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!, herdrSession: "", program: .claude,
                conversationID: "conversation"),
            adapterRevision: 1, transcriptPath: "/work/transcript.jsonl", head: Data("head".utf8), coverageStart: 0,
            coverageEnd: 0, reachedStart: true, title: nil, entries: [], savedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private enum CacheChange: CaseIterable {
        case append, burst, replaceTail, turns, backgroundWork, metadata, large, coverageStart
    }

    private struct CacheWriter {
        var document = TranscriptDifferentialPropertyTests.document()
        private var serial = 0

        private mutating func entry(_ rng: inout SeededSplitMix64, padding: Int = 0) -> ChatEntry {
            serial += 1
            let text = TranscriptDifferentialPropertyTests.text(&rng) + String(repeating: "x", count: padding)
            let content: ChatEntry.Content = switch rng.nextInt(in: 0...2) {
            case 0: .user(ChatUserMessage(text: text))
            case 1: .assistant(ChatAssistantMessage(text: text))
            default: .reasoning(ChatReasoning(text: text, durationMilliseconds: serial))
            }
            return ChatEntry(id: ChatEntryID(rawValue: "entry\(serial)"), sourceOffset: UInt64(serial * 100), content: content)
        }

        mutating func append(_ count: Int, _ rng: inout SeededSplitMix64, padding: Int = 0) {
            for _ in 0..<count { document.entries.append(entry(&rng, padding: padding)) }
        }

        private mutating func changeTurns(_ rng: inout SeededSplitMix64) {
            guard var turns = document.turns, !rng.nextBool(probability: 0.2) else {
                document.turns = document.turns == nil ? [] : nil
                return
            }
            turns.removeLast(min(turns.count, rng.nextInt(in: 0...10)))
            for _ in 0..<rng.nextInt(in: 0...18) {
                serial += 1
                turns.append(
                    ChatTurn(
                        firstEntryID: ChatEntryID(rawValue: "entry\(serial)"),
                        startedAt: Date(timeIntervalSince1970: Double(serial)), ending: rng.pick(from: [nil, .completed])))
            }
            document.turns = turns
        }

        private func backgroundWork(_ rng: inout SeededSplitMix64) -> [ChatBackgroundWorkItem]? {
            guard rng.nextBool(probability: 0.7) else { return nil }
            return (0..<rng.nextInt(in: 0...3)).map { index in
                ChatBackgroundWorkItem(
                    id: "work\(index)", kind: .command, title: rng.words(1...3),
                    state: rng.pick(from: [.running, .completed, .failed]), launchOffset: UInt64(index))
            }
        }

        mutating func apply(_ change: CacheChange, _ rng: inout SeededSplitMix64) {
            document.savedAt += TimeInterval(rng.nextInt(in: 0...90))
            document.coverageEnd += UInt64(rng.nextInt(in: 0...500))
            switch change {
            case .append: append(rng.nextInt(in: 1...5), &rng)
            case .burst: append(rng.nextInt(in: 127...130), &rng)
            case .replaceTail:
                document.entries.removeLast(min(document.entries.count, rng.nextInt(in: 28...36)))
                append(rng.nextInt(in: 0...4), &rng)
            case .turns: changeTurns(&rng)
            case .backgroundWork: document.backgroundWork = backgroundWork(&rng)
            case .metadata:
                document.title = rng.pick(from: [nil, rng.words(1...3)])
                document.model = rng.pick(from: [nil, "model"])
                document.effort = rng.pick(from: [nil, "high"])
                document.permissionMode = rng.pick(from: [nil, "plan"])
                document.latestPromptOffset = rng.pick(from: [nil, UInt64(serial)])
                document.tailAnchor = rng.pick(from: [nil, Data("tail\(serial)".utf8)])
                document.hadTransientState = rng.pick(from: [nil, true, false])
                document.olderAwaitsUser = rng.pick(from: [nil, true, false])
            case .large: append(1, &rng, padding: 60_000)
            case .coverageStart: document.coverageStart += 1
            }
        }
    }

    @Test("Incremental saves load as full snapshots do", arguments: UInt64(1)...10)
    func deltaSavesMatchFullSnapshots(seed: UInt64) async throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        let (incremental, full) = (CacheRig(), CacheRig())
        defer {
            incremental.remove()
            full.remove()
        }
        var writer = CacheWriter()
        let key = writer.document.key
        var snapshot = writer.document
        var deltaSaves = 0

        for step in 1...40 {
            run.step = step
            let change = rng.nextBool() ? .append : rng.pick(from: CacheChange.allCases)
            writer.apply(change, &rng)
            if rng.nextBool(probability: 0.08) { await incremental.cache.clearSavedBaselines() }
            await incremental.cache.save(writer.document)
            await full.cache.clearSavedBaselines()
            await full.cache.save(writer.document)

            let hasSidecar = incremental.sidecarSize(key) > 0
            deltaSaves += hasSidecar ? 1 : 0
            if !hasSidecar { snapshot = writer.document }
            try run.require(full.sidecarSize(key) == 0, "the full-snapshot oracle wrote a sidecar")
            let (loaded, oracle) = (await incremental.cache.load(key), await full.cache.load(key))
            try run.require(oracle == .hit(writer.document), "a full snapshot lost something after \(change)")
            try run.require(loaded == oracle, "\(change) loads differently, sidecar \(incremental.sidecarSize(key)) bytes")

            guard hasSidecar, rng.nextBool(probability: 0.15) else { continue }
            try incremental.tearLastRecord(key, dropping: rng.nextInt(in: 2...20))
            guard rng.nextBool() else { continue }
            let recovered = await incremental.cache.load(key)
            try run.require(recovered == .hit(snapshot), "a torn sidecar did not fall back to its snapshot")
            try run.require(incremental.sidecarSize(key) == 0, "a torn sidecar was kept")
        }
        try run.require(deltaSaves >= 10, "only \(deltaSaves) saves were incremental")
    }

    @Test("A long run of small saves compacts without losing any")
    func longSidecarCompacts() async throws {
        var rng = SeededSplitMix64(seed: 200)
        var run = PropertyRun(seed: 200)
        let rig = CacheRig()
        defer { rig.remove() }
        var writer = CacheWriter()
        let key = writer.document.key
        var compactions: [Int] = []
        var previousSize = 0
        for step in 0...410 {
            run.step = step
            writer.append(1, &rng)
            await rig.cache.save(writer.document)
            let size = rig.sidecarSize(key)
            if size < previousSize {
                compactions.append(step)
                let compacted = await rig.cache.load(key)
                try run.require(compacted == .hit(writer.document), "compaction lost an entry")
            }
            previousSize = size
        }
        #expect(compactions == [201, 402])
        #expect(await rig.cache.load(key) == .hit(writer.document))
    }

    @Test("Incremental streaming inside unclosed code fences matches full Markdown parse")
    func incrementalUnclosedCodeFenceMatchesFullParse() {
        let intro = String(repeating: "Intro paragraph with **bold** and `code` tokens. ", count: 12)
        let scenarios: [[String]] = [
            [
                intro,
                "\n\n```swift\n",
                "func compute(_ n: Int) -> Int {\n",
                "    var total = 0\n",
                "    // image path line: /tmp/preview.png\n",
                "    for i in 0..<n { total += i }\n",
                "    return total\n",
                "}\n",
                "```",
                "\n\nClosing paragraph after Swift block.",
            ],
            [
                intro,
                "\n\n~~~\n",
                "line one\n",
                "```not-a-closing-fence\n",
                "line three\n\n",
                "~~~\n\nAfter tilde block.",
            ],
            [
                intro,
                "\n\n````markdown\n",
                "```python\n",
                "print('hello')\n",
                "```\n",
                "still inside outer fence\n",
                "````\n\nDone.",
            ],
            [
                "```rust\n" + String(repeating: "let value: usize = 42;\n", count: 30),
                "println!(\"{}\", value);\n",
                "```",
            ],
            [
                String(repeating: "words ", count: 90) + "\n```swift\n",
                "let x = 12\n",
                "let y = 2\n",
                "let z = 3",
                "\n```",
            ],
            [
                intro,
                "\n\n```swift\n\u{FEFF}abc",
                "\nlet d = 4\n```",
            ],
        ]

        for chunks in scenarios {
            var source = ""
            var state: ChatMarkdown.IncrementalState? = nil
            for chunk in chunks {
                source += chunk
                let (incremental, nextState) = ChatMarkdown.blocksIncremental(from: source, previousState: state)
                let full = ChatMarkdown.blocks(from: source)
                #expect(incremental == full, "Mismatch for streaming chunk: \(chunk.prefix(40))")
                state = nextState
            }
        }

        var singleLFSource = String(repeating: "words ", count: 90) + "\n```swift\nlet x = 12\n"
        let (firstBlocks, firstState) = ChatMarkdown.blocksIncremental(from: singleLFSource, previousState: nil)
        #expect(firstBlocks == ChatMarkdown.blocks(from: singleLFSource))
        #expect(firstState?.usedUnclosedFenceFastPath == true)
        singleLFSource += "let y = 2\n"
        let (secondBlocks, secondState) = ChatMarkdown.blocksIncremental(from: singleLFSource, previousState: firstState)
        #expect(secondBlocks == ChatMarkdown.blocks(from: singleLFSource))
        #expect(secondState?.usedUnclosedFenceFastPath == true)
        #expect(ChatMarkdown.fastPathUnclosedFencedCodeBlock(from: "```swift\n\u{FEFF}abc") == nil)
    }
}
