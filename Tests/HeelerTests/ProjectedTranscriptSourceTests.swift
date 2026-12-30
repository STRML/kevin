import Foundation
import Synchronization
import Testing

@testable import Heeler

@MainActor
@Suite("Projected transcript source & live wiring")
struct ProjectedTranscriptSourceTests {
    nonisolated private static let hostID = UUID(uuidString: "A1111111-2222-3333-4444-555555555555")!
    nonisolated private static let claudeSessionID = "e951205e-24af-4a5e-baa7-3ccbebd2de2c"
    nonisolated private static let agyCoordinatorID = "48193a76-cd29-4463-9c08-1cf07508f016"
    nonisolated private static let claudePath = "/home/dev/.claude/projects/-home-dev-proj/e951205e-24af-4a5e-baa7-3ccbebd2de2c.jsonl"
    nonisolated private static let agyPath = "/home/dev/.gemini/antigravity-cli/brain/48193a76-cd29-4463-9c08-1cf07508f016/.system_generated/logs/transcript_full.jsonl"
    nonisolated private static let nowDate = Date(timeIntervalSince1970: 1_791_500_000)

    private actor FakeSFTPFiles {
        var dataByPath: [String: Data] = [:]
        private(set) var statusPaths: [String] = []
        private(set) var listRequests: [RemoteFileListingRequest] = []
        private(set) var readRanges: [RemoteFileRange] = []

        func setFile(_ data: Data, at path: String) {
            dataByPath[path] = data
        }

        func append(_ chunk: Data, to path: String) {
            var current = dataByPath[path] ?? Data()
            current.append(chunk)
            dataByPath[path] = current
        }

        var totalCalls: Int {
            statusPaths.count + listRequests.count + readRanges.count
        }

        func hostFiles(home: String = "/home/dev") -> ChatHostFiles {
            ChatHostFiles(
                status: { path in
                    await self.recordStatus(path)
                },
                list: { request in
                    await self.recordList(request)
                },
                read: { range in
                    try await self.recordRead(range)
                },
                home: { home }
            )
        }

        private func recordStatus(_ path: String) -> RemoteFileStatus? {
            statusPaths.append(path)
            guard let data = dataByPath[path] else { return nil }
            return RemoteFileStatus(kind: .regular, size: UInt64(data.count), modificationTime: 1)
        }

        private func recordList(_ request: RemoteFileListingRequest) -> RemoteFileListing? {
            listRequests.append(request)
            let prefix = request.directory.hasSuffix("/") ? request.directory : request.directory + "/"
            var entries: [RemoteFileEntry] = []
            for (path, data) in dataByPath where path.hasPrefix(prefix) {
                let rel = String(path.dropFirst(prefix.count))
                if !rel.contains("/") {
                    entries.append(
                        RemoteFileEntry(
                            name: rel,
                            status: RemoteFileStatus(kind: .regular, size: UInt64(data.count), modificationTime: 1)
                        )
                    )
                }
            }
            return RemoteFileListing(entries: entries.sorted { $0.name < $1.name })
        }

        private func recordRead(_ range: RemoteFileRange) throws -> RemoteFileSlice {
            readRanges.append(range)
            guard let data = dataByPath[range.path] else {
                throw TransportError.hostFileUnreadable(status: 2)
            }
            let start = range.offset >= UInt64(data.count) ? data.count : Int(range.offset)
            let end = min(start + max(0, range.maxBytes), data.count)
            return RemoteFileSlice(data: Data(data[start..<end]), length: UInt64(data.count))
        }
    }

    @Test func claudeTailPageAndSinceWorkEndToEndWithZeroSFTPReads() async throws {
        let sftp = FakeSFTPFiles()
        let requests = Mutex<[ProjectedTranscriptClient.BridgeRequest]>([])

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                requests.withLock { $0.append(req) }
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9001}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(Self.claudePath)",
                      "fileSize": 8192,
                      "totalRows": 7,
                      "nextSeq": 7,
                      "rows": [
                        {"seq": 5, "byteOff": 4000, "byteLen": 200, "type": "user", "role": "user", "ts": "2026-12-03T01:00:00Z", "text": "Tail user prompt"},
                        {"seq": 6, "byteOff": 4201, "byteLen": 300, "type": "assistant", "role": "assistant", "ts": "2026-12-03T01:00:02Z", "text": "Tail assistant reply"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/page":
                    let before = req.queryItems.first(where: { $0.name == "before" })?.value ?? ""
                    let json: String
                    if before == "5" {
                        json = """
                        {
                          "path": "\(Self.claudePath)",
                          "fileSize": 8192,
                          "totalRows": 7,
                          "before": 5,
                          "hasMore": true,
                          "rows": [
                            {"seq": 4, "byteOff": 3000, "byteLen": 150, "type": "assistant", "role": "assistant", "ts": "2026-12-03T00:59:50Z", "text": "Older assistant turn"}
                          ]
                        }
                        """
                    } else {
                        json = """
                        {
                          "path": "\(Self.claudePath)",
                          "fileSize": 8192,
                          "totalRows": 7,
                          "before": 4,
                          "hasMore": false,
                          "rows": []
                        }
                        """
                    }
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    let json = """
                    {
                      "path": "\(Self.claudePath)",
                      "fileSize": 9000,
                      "totalRows": 8,
                      "nextSeq": 8,
                      "reset": false,
                      "rows": [
                        {"seq": 7, "byteOff": 4502, "byteLen": 250, "type": "assistant", "role": "assistant", "ts": "2026-12-03T01:00:10Z", "text": "Live streamed reply"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var adapter = try #require(ChatTranscriptAdapter.standard(for: .claude))
        adapter.makeRecordSource = { sessionID, root in
            ProjectedTranscriptSource(
                program: .claude,
                sessionID: sessionID,
                transcriptRoot: root,
                explicitPath: Self.claudePath,
                client: client
            )
        }

        let reference = ConversationReference(program: .claude, sessionID: Self.claudeSessionID)
        let engine = ChatConversationEngine(
            reference: reference,
            cacheKey: ChatCacheKey(hostID: Self.hostID, socketLocation: .defaultSession, reference: reference),
            files: await sftp.hostFiles(),
            cache: VolatileChatTranscriptCache(),
            adapter: adapter,
            now: { Self.nowDate }
        )

        let opened = await engine.open(directories: ["/home/dev/proj"], context: ChatProjectionContext(activity: .idle))
        #expect(opened.phase == .following(path: Self.claudePath))
        #expect(opened.older == .available)
        let openedTexts = opened.transcript.entries.compactMap { entry -> String? in
            switch entry.content {
            case .user(let msg): return msg.text
            case .assistant(let msg): return msg.text
            default: return nil
            }
        }
        #expect(openedTexts == ["Tail user prompt", "Tail assistant reply"])

        let paged = await engine.loadOlder(context: ChatProjectionContext(activity: .idle), automatic: false)
        let pagedTexts = paged.transcript.entries.compactMap { entry -> String? in
            if case .assistant(let msg) = entry.content { return msg.text }
            if case .user(let msg) = entry.content { return msg.text }
            return nil
        }
        #expect(pagedTexts == ["Older assistant turn", "Tail user prompt", "Tail assistant reply"])

        let polled = await engine.poll(context: ChatProjectionContext(activity: .idle))
        let polledTexts = polled.transcript.entries.compactMap { entry -> String? in
            if case .assistant(let msg) = entry.content { return msg.text }
            if case .user(let msg) = entry.content { return msg.text }
            return nil
        }
        #expect(polledTexts == ["Older assistant turn", "Tail user prompt", "Tail assistant reply", "Live streamed reply"])

        // Zero SFTP calls on any path for health + tail + page + since.
        #expect(await sftp.totalCalls == 0)
        let seenPaths = requests.withLock { $0.map(\.path) }
        #expect(seenPaths == ["/v1/health", "/v1/tail", "/v1/page", "/v1/since"])
        let sinceAfter = requests.withLock {
            $0.last?.queryItems.first(where: { $0.name == "after" })?.value
        }
        #expect(sinceAfter == "6")
    }

    /// An index client answering `/v1/tail` with `rows` and `/v1/since`
    /// with `sinceRows`. The index's rows carry a record's type, role and
    /// text, without `isCompactSummary` or a system record's subtype.
    private static func claudeIndexClient(
        rows: [[String: Any]], sinceRows: [[String: Any]] = []
    ) throws -> ProjectedTranscriptClient {
        let nextSeq = ((rows.last?["seq"] as? Int) ?? 0) + 1
        let tail = try JSONSerialization.data(withJSONObject: [
            "path": claudePath, "fileSize": 65_536, "totalRows": nextSeq, "nextSeq": nextSeq, "rows": rows,
        ])
        let since = try JSONSerialization.data(withJSONObject: [
            "path": claudePath, "fileSize": 70_000, "totalRows": nextSeq + sinceRows.count,
            "nextSeq": nextSeq + sinceRows.count, "reset": false, "rows": sinceRows,
        ])
        return ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9001}"#.utf8))
                case "/v1/tail":
                    return .init(statusCode: 200, body: tail)
                case "/v1/since":
                    return .init(statusCode: 200, body: since)
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
    }

    private func claudeEngine(
        rows: [[String: Any]], sinceRows: [[String: Any]] = []
    ) async throws -> ChatConversationEngine {
        let client = try Self.claudeIndexClient(rows: rows, sinceRows: sinceRows)
        var adapter = try #require(ChatTranscriptAdapter.standard(for: .claude))
        adapter.makeRecordSource = { sessionID, root in
            ProjectedTranscriptSource(
                program: .claude, sessionID: sessionID, transcriptRoot: root, explicitPath: Self.claudePath,
                client: client)
        }
        let reference = ConversationReference(program: .claude, sessionID: Self.claudeSessionID)
        return ChatConversationEngine(
            reference: reference,
            cacheKey: ChatCacheKey(hostID: Self.hostID, socketLocation: .defaultSession, reference: reference),
            files: await FakeSFTPFiles().hostFiles(),
            cache: VolatileChatTranscriptCache(),
            adapter: adapter,
            now: { Self.nowDate }
        )
    }

    private static let idle = ChatProjectionContext(activity: .idle)

    private static func claudeRow(seq: Int, type: String, text: String) -> [String: Any] {
        [
            "seq": seq, "byteOff": seq * 1_000, "byteLen": 900, "type": type,
            "role": type == "user" || type == "assistant" ? type : "system",
            "ts": "2026-12-03T01:00:0\(seq)Z", "text": text,
        ]
    }

    private static func userTexts(_ snapshot: ChatConversationSnapshot) -> [String] {
        snapshot.transcript.entries.compactMap { entry in
            if case .user(let message) = entry.content { return message.text }
            return nil
        }
    }

    private static func dividers(_ snapshot: ChatConversationSnapshot) -> [ChatDivider] {
        snapshot.transcript.entries.compactMap { entry in
            if case .divider(let divider) = entry.content { return divider }
            return nil
        }
    }

    /// As Claude Code 2.1.358 writes it, reminder block included.
    private static let compactionSummary =
        ClaudeTranscriptProjection.compactionPreamble + """


            <system-reminder>
            <tools-used-before-summary>Bash, Edit</tools-used-before-summary>
            </system-reminder>
            Summary:
            1. Primary Request and Intent:
               Add a retry to the payment call.

            2. Key Technical Concepts:
               - Backoff
            """

    /// Claude Code 2.1.358 writes a record off the conversation between a
    /// boundary and its summary.
    private static let compactionRows: [[String: Any]] = [
        claudeRow(seq: 4, type: "system", text: "Conversation compacted"),
        claudeRow(seq: 5, type: "data-flow-records", text: ""),
        claudeRow(seq: 6, type: "user", text: compactionSummary),
    ]

    @Test func claudeCompactionSummaryRowPreviewsUnderTheDividerInsteadOfAsAUserMessage() async throws {
        let engine = try await claudeEngine(
            rows: [
                Self.claudeRow(seq: 2, type: "user", text: "Prompt before compaction"),
                Self.claudeRow(seq: 3, type: "assistant", text: "Reply before compaction"),
            ] + Self.compactionRows + [Self.claudeRow(seq: 7, type: "assistant", text: "Reply after compaction")])
        let opened = await engine.open(directories: ["/home/dev/proj"], context: Self.idle)
        #expect(opened.phase == .following(path: Self.claudePath))
        #expect(Self.userTexts(opened) == ["Prompt before compaction"])
        #expect(Self.dividers(opened).map(\.kind) == [.compaction])
        #expect(Self.dividers(opened).first?.detail?.hasPrefix("Add a retry to the payment call.") == true)
        let assistantTexts = opened.transcript.entries.compactMap { entry -> String? in
            if case .assistant(let message) = entry.content { return message.text }
            return nil
        }
        #expect(assistantTexts == ["Reply before compaction", "Reply after compaction"])
    }

    @Test func claudeCompactionSummaryRowArrivingAfterItsBoundaryPreviewsUnderTheDivider() async throws {
        let engine = try await claudeEngine(
            rows: [
                Self.claudeRow(seq: 3, type: "assistant", text: "Reply before compaction"),
                Self.compactionRows[0],
            ],
            sinceRows: Array(Self.compactionRows.dropFirst()))
        let opened = await engine.open(directories: ["/home/dev/proj"], context: Self.idle)
        #expect(Self.dividers(opened).map(\.detail) == [nil])
        let polled = await engine.poll(context: Self.idle)
        #expect(Self.userTexts(polled).isEmpty)
        #expect(Self.dividers(polled).first?.detail?.hasPrefix("Add a retry to the payment call.") == true)
    }

    @Test func claudeCompactionSummaryRowWithoutItsBoundaryAmongTheRowsReadStaysHidden() async throws {
        // The rows read start at the summary, then one record before it.
        for rows in [Array(Self.compactionRows.dropFirst(2)), Array(Self.compactionRows.dropFirst())] {
            let engine = try await claudeEngine(
                rows: rows + [Self.claudeRow(seq: 7, type: "assistant", text: "Reply after compaction")])
            let opened = await engine.open(directories: ["/home/dev/proj"], context: Self.idle)
            #expect(Self.userTexts(opened).isEmpty)
            #expect(opened.transcript.entries.count == 1)
        }
    }

    @Test func claudePromptPastedWithTheCompactionOpeningAfterAMessageStaysAUserMessage() async throws {
        let before = [
            Self.claudeRow(seq: 4, type: "user", text: "First prompt"),
            Self.claudeRow(seq: 5, type: "assistant", text: "First reply"),
        ]
        let pasted = Self.claudeRow(seq: 6, type: "user", text: Self.compactionSummary)

        // Read with the rows before it.
        let together = try await claudeEngine(rows: before + [pasted])
        let opened = await together.open(directories: ["/home/dev/proj"], context: Self.idle)
        #expect(Self.userTexts(opened) == ["First prompt", Self.compactionSummary])
        #expect(Self.dividers(opened).isEmpty)

        // Arriving alone while Chat follows the conversation.
        let live = try await claudeEngine(rows: before, sinceRows: [pasted])
        _ = await live.open(directories: ["/home/dev/proj"], context: Self.idle)
        let polled = await live.poll(context: Self.idle)
        #expect(Self.userTexts(polled) == ["First prompt", Self.compactionSummary])
        #expect(Self.dividers(polled).isEmpty)

        // Single user-only, assistant-only, and typeless role=user predecessors each keep the pasted prompt visible.
        let singlePredecessors: [[String: Any]] = [
            Self.claudeRow(seq: 4, type: "user", text: "Only user"),
            Self.claudeRow(seq: 4, type: "assistant", text: "Only assistant"),
            [
                "seq": 4, "byteOff": 4_000, "byteLen": 900, "type": "record",
                "role": "user", "ts": "2026-12-03T01:00:04Z", "text": "Typeless user",
            ],
        ]
        for predecessor in singlePredecessors {
            let engine = try await claudeEngine(rows: [
                predecessor,
                Self.claudeRow(seq: 5, type: "user", text: Self.compactionSummary),
            ])
            let snap = await engine.open(directories: ["/home/dev/proj"], context: Self.idle)
            #expect(Self.userTexts(snap).contains(Self.compactionSummary))
            #expect(Self.dividers(snap).isEmpty)
        }
    }

    @Test func claudeCompactionSummaryRecognizedAcrossManyIntermediateRowsAndRejectsNonBoundaryOrToolRows() async throws {
        // Ten non-message records between compact_boundary and summary still classify as a compaction summary.
        var rows: [[String: Any]] = [
            Self.claudeRow(seq: 1, type: "user", text: "Earlier prompt"),
            Self.claudeRow(seq: 2, type: "system", text: "Conversation compacted"),
        ]
        for seq in 3...12 {
            rows.append(Self.claudeRow(seq: seq, type: "attachment", text: ""))
        }
        rows.append(Self.claudeRow(seq: 13, type: "user", text: Self.compactionSummary))
        let wide = try await claudeEngine(rows: rows)
        let wideOpened = await wide.open(directories: ["/home/dev/proj"], context: Self.idle)
        #expect(Self.userTexts(wideOpened) == ["Earlier prompt"])
        #expect(Self.dividers(wideOpened).map(\.kind) == [.compaction])
        #expect(Self.dividers(wideOpened).first?.detail?.hasPrefix("Add a retry to the payment call.") == true)

        // A non-system row or system+role=user row with "Conversation compacted" is not a compact_boundary.
        let fakeBoundaryRows: [[String: Any]] = [
            Self.claudeRow(seq: 2, type: "user", text: "Prior prompt"),
            Self.claudeRow(seq: 3, type: "attachment", text: "Conversation compacted"),
            [
                "seq": 4, "byteOff": 4_000, "byteLen": 900, "type": "system",
                "role": "user", "ts": "2026-12-03T01:00:04Z", "text": "Conversation compacted",
            ],
            Self.claudeRow(seq: 5, type: "user", text: Self.compactionSummary),
        ]
        let fakeEngine = try await claudeEngine(rows: fakeBoundaryRows)
        let fakeOpened = await fakeEngine.open(directories: ["/home/dev/proj"], context: Self.idle)
        #expect(Self.userTexts(fakeOpened).contains(Self.compactionSummary))
        #expect(Self.dividers(fakeOpened).isEmpty)

        // A user row with tools stays a user/tool_result row even after a compact_boundary.
        let toolSummaryRow: [String: Any] = [
            "seq": 6, "byteOff": 6_000, "byteLen": 900, "type": "user",
            "role": "user", "ts": "2026-12-03T01:00:06Z", "text": Self.compactionSummary,
            "tools": [["name": "tool_result", "summary": "ok"]],
        ]
        var toolSource = ProjectedTranscriptSource(
            program: .claude, sessionID: Self.claudeSessionID, explicitPath: Self.claudePath,
            client: try Self.claudeIndexClient(rows: [
                Self.claudeRow(seq: 4, type: "system", text: "Conversation compacted"),
                toolSummaryRow,
            ]))
        let toolLines = try #require(try await toolSource.open(await FakeSFTPFiles().hostFiles()))
        if case .claude(let record) = toolLines.last?.predecoded {
            #expect(record.isCompactSummary == false)
        } else {
            Issue.record("Expected predecoded ClaudeRecord")
        }
    }

    @Test func claudeCompactionRowsKeepTheirMarksInTheLinesBytes() async throws {
        var source = ProjectedTranscriptSource(
            program: .claude, sessionID: Self.claudeSessionID, explicitPath: Self.claudePath,
            client: try Self.claudeIndexClient(rows: Self.compactionRows))
        let lines = try #require(try await source.open(await FakeSFTPFiles().hostFiles()))
        #expect(lines.count == 3)

        // What a reader of the bytes decodes matches the predecoded record.
        let decoded = try lines.map { line in
            try #require(try JSONSerialization.jsonObject(with: line.data) as? [String: Any])
        }
        #expect(decoded[0]["type"] as? String == "system")
        #expect(decoded[0]["subtype"] as? String == "compact_boundary")
        #expect(decoded[0]["content"] as? String == "Conversation compacted")
        #expect(decoded[1]["subtype"] == nil)
        #expect(decoded[2]["type"] as? String == "user")
        #expect(decoded[2]["isCompactSummary"] as? Bool == true)

        let records = lines.compactMap { line -> ClaudeRecord? in
            if case .claude(let record) = line.predecoded { return record }
            return nil
        }
        #expect(records.map(\.isCompactBoundary) == [true, false, false])
        #expect(records.map(\.isCompactSummary) == [false, false, true])
    }

    @Test func agyTailAndSinceWorkWithZeroSFTPReads() async throws {
        let sftp = FakeSFTPFiles()
        let pollPhase = Mutex(0)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9002}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(Self.agyPath)",
                      "fileSize": 2048,
                      "totalRows": 2,
                      "nextSeq": 2,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": 120, "type": "USER_INPUT", "role": "user", "text": "Ship phase 2"},
                        {"seq": 1, "byteOff": 121, "byteLen": 180, "type": "PLANNER_RESPONSE", "role": "assistant", "text": "Wiring projected index"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    let step = pollPhase.withLock { count -> Int in count += 1; return count }
                    if step == 1 {
                        let json = """
                        {
                          "path": "\(Self.agyPath)",
                          "fileSize": 2400,
                          "totalRows": 3,
                          "nextSeq": 3,
                          "reset": false,
                          "rows": [
                            {"seq": 2, "byteOff": 302, "byteLen": 140, "type": "PLANNER_RESPONSE", "role": "assistant", "text": "Done streaming"}
                          ]
                        }
                        """
                        return .init(statusCode: 200, body: Data(json.utf8))
                    }
                    return .init(statusCode: 200, body: Data(#"{"path":"\#(Self.agyPath)","fileSize":2400,"totalRows":3,"nextSeq":3,"reset":false,"rows":[]}"#.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var adapter = try #require(ChatTranscriptAdapter.standard(for: .agy))
        adapter.makeRecordSource = { sessionID, root in
            ProjectedTranscriptSource(
                program: .agy,
                sessionID: sessionID,
                transcriptRoot: root,
                explicitPath: Self.agyPath,
                client: client
            )
        }

        let reference = ConversationReference(program: .agy, sessionID: Self.agyCoordinatorID)
        let engine = ChatConversationEngine(
            reference: reference,
            cacheKey: ChatCacheKey(hostID: Self.hostID, socketLocation: .defaultSession, reference: reference),
            files: await sftp.hostFiles(),
            cache: VolatileChatTranscriptCache(),
            adapter: adapter,
            now: { Self.nowDate }
        )

        let opened = await engine.open(directories: [], context: ChatProjectionContext(activity: .idle))
        #expect(opened.phase == .following(path: Self.agyPath))
        let polled = await engine.poll(context: ChatProjectionContext(activity: .idle))
        let messages = polled.transcript.entries.compactMap { entry -> String? in
            if case .user(let u) = entry.content { return u.text }
            if case .assistant(let a) = entry.content { return a.text }
            return nil
        }
        #expect(messages == ["Ship phase 2", "Wiring projected index", "Done streaming"])
        #expect(await sftp.totalCalls == 0)
    }

    @Test func blobHydratesStrippedToolOutputAndImageWithoutSFTPReads() async throws {
        let sftp = FakeSFTPFiles()
        let fullOutput = "HEADER\n" + String(repeating: "hydrated-line-payload-", count: 160) + "\nTAIL-END"
        let escapedOutput = fullOutput.replacingOccurrences(of: "\n", with: "\\n")
        let fullToolResultLine = Data(
            """
            {"type":"user","uuid":"raw-u-1","parentUuid":"raw-a-1","timestamp":"2026-12-03T01:00:05Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"original_server_call_99","content":"\(escapedOutput)"}]}}
            """.utf8
        )
        let imageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03])
        let blobRequests = Mutex<[ProjectedTranscriptClient.BridgeRequest]>([])

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9003}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(Self.claudePath)",
                      "fileSize": 10000,
                      "totalRows": 2,
                      "nextSeq": 2,
                      "rows": [
                        {
                          "seq": 0,
                          "byteOff": 100,
                          "byteLen": 220,
                          "type": "assistant",
                          "role": "assistant",
                          "ts": "2026-12-03T01:00:00Z",
                          "text": "",
                          "tools": [
                            {"name": "bash", "summary": "cat large.log", "blob": {"offset": 500, "length": \(fullToolResultLine.count), "bytes": \(fullToolResultLine.count)}}
                          ],
                          "images": [
                            {"blob": {"offset": 4000, "length": \(imageBytes.count), "bytes": \(imageBytes.count)}}
                          ]
                        },
                        {
                          "seq": 1,
                          "byteOff": 500,
                          "byteLen": \(fullToolResultLine.count),
                          "type": "user",
                          "role": "user",
                          "ts": "2026-12-03T01:00:05Z",
                          "text": "",
                          "tools": [
                            {"name": "tool_result", "summary": "[Tool output omitted; tap to hydrate]"}
                          ]
                        }
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    blobRequests.withLock { $0.append(req) }
                    let offsetQuery = req.queryItems.first(where: { $0.name == "offset" })?.value
                    if offsetQuery == "500" {
                        return .init(statusCode: 200, body: fullToolResultLine)
                    }
                    if offsetQuery == "4000" {
                        return .init(statusCode: 200, body: imageBytes)
                    }
                    return .init(statusCode: 404, body: Data())
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var adapter = try #require(ChatTranscriptAdapter.standard(for: .claude))
        adapter.makeRecordSource = { sessionID, root in
            ProjectedTranscriptSource(
                program: .claude,
                sessionID: sessionID,
                transcriptRoot: root,
                explicitPath: Self.claudePath,
                client: client
            )
        }

        let reference = ConversationReference(program: .claude, sessionID: Self.claudeSessionID)
        let engine = ChatConversationEngine(
            reference: reference,
            cacheKey: ChatCacheKey(hostID: Self.hostID, socketLocation: .defaultSession, reference: reference),
            files: await sftp.hostFiles(),
            cache: VolatileChatTranscriptCache(),
            adapter: adapter,
            now: { Self.nowDate }
        )

        let opened = await engine.open(directories: [], context: ChatProjectionContext(activity: .idle))
        let tool = try #require(
            opened.transcript.entries.compactMap { entry -> ChatToolActivity? in
                if case .tool(let activity) = entry.content { return activity }
                return nil
            }.first
        )

        let expandedResult = await engine.output(of: tool)
        guard case .success(let expanded) = expandedResult else {
            Issue.record("Expected expanded tool output from /v1/blob hydration, got \(expandedResult)")
            return
        }
        let hydratedText = try #require(expanded.preview?.text)
        #expect(hydratedText.contains("HEADER"))
        #expect(hydratedText.contains("hydrated-line-payload-"))

        // Also test explicit blob hydration for image payloads.
        var directSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: Self.claudePath,
            client: client
        )
        _ = try await directSource.open(await sftp.hostFiles())
        let hydratedImage = try await directSource.hydrateBlob(
            ProjectedBlobRef(offset: 4000, length: UInt64(imageBytes.count), bytes: imageBytes.count),
            files: await sftp.hostFiles()
        )
        #expect(hydratedImage == imageBytes)

        let seenBlobs = blobRequests.withLock {
            $0.compactMap { $0.queryItems.first(where: { $0.name == "offset" })?.value }
        }
        #expect(seenBlobs == ["500", "4000"])
        #expect(await sftp.totalCalls == 0)
    }

    @Test func fallsBackToSFTPWhenHealthFailsOrReturns404AndWhenSinceDrops() async throws {
        let sftp = FakeSFTPFiles()
        let sftpLine1 = Data(
            #"{"type":"user","uuid":"u1","parentUuid":null,"timestamp":"2026-12-03T01:00:00Z","message":{"role":"user","content":"From SFTP initial"}}"#
                .utf8
        ) + Data([0x0A])
        let sftpLine2 = Data(
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","timestamp":"2026-12-03T01:00:01Z","message":{"role":"assistant","content":[{"type":"text","text":"From SFTP appended"}]}}"#
                .utf8
        ) + Data([0x0A])
        await sftp.setFile(sftpLine1, at: Self.claudePath)

        // 1) /v1/health returns 404 -> open falls back to SFTP immediately.
        let unhealthy404Client = ProjectedTranscriptClient(
            transport: .bridge { req in
                if req.path == "/v1/health" {
                    return .init(statusCode: 404, body: Data())
                }
                Issue.record("Should not query projected endpoints when /v1/health returns 404")
                return .init(statusCode: 404, body: Data())
            }
        )
        var fallbackSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: Self.claudePath,
            client: unhealthy404Client
        )
        let openedFallback = try #require(try await fallbackSource.open(await sftp.hostFiles()))
        #expect(!fallbackSource.isUsingProjectedIndex)
        #expect(openedFallback.count == 1)
        #expect(await sftp.readRanges.count >= 1)

        // 2) /v1/health throws connection refused -> open falls back to SFTP cleanly.
        let refusedClient = ProjectedTranscriptClient(
            transport: .bridge { _ in
                throw ProjectedTranscriptClientError.unavailable
            }
        )
        var refusedSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: Self.claudePath,
            client: refusedClient
        )
        let openedRefused = try #require(try await refusedSource.open(await sftp.hostFiles()))
        #expect(!refusedSource.isUsingProjectedIndex)
        #expect(openedRefused.count == 1)

        // 3) Healthy tail followed by /v1/since dropping with 404 -> poll transitions to SFTP seamlessly.
        let tailLine0 = #"{"seq":0,"byteOff":0,"byteLen":\#(sftpLine1.count - 1),"type":"user","role":"user","ts":"2026-12-03T01:00:00Z","text":"From SFTP initial"}"#
        let midDropClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9004}"#.utf8))
                case "/v1/tail":
                    return .init(
                        statusCode: 200,
                        body: Data(#"{"path":"\#(Self.claudePath)","fileSize":\#(sftpLine1.count),"totalRows":1,"nextSeq":1,"rows":[\#(tailLine0)]}"#.utf8)
                    )
                case "/v1/since":
                    return .init(statusCode: 404, body: Data())
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var droppingSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: Self.claudePath,
            client: midDropClient
        )
        _ = try await droppingSource.open(await sftp.hostFiles())
        #expect(droppingSource.isUsingProjectedIndex)

        await sftp.append(sftpLine2, to: Self.claudePath)
        let pollChange = try await droppingSource.poll(await sftp.hostFiles())
        #expect(!droppingSource.isUsingProjectedIndex)
        switch pollChange {
        case .reset(let lines, _), .appended(let lines):
            #expect(lines.count >= 1)
        default:
            Issue.record("Expected SFTP fallback poll to deliver transcript lines, got \(pollChange)")
        }
    }

    @Test func afterCursorAdvancesWithoutSkippingOrDuplicatingAcrossEmptyAndResetResponses() async throws {
        let sftp = FakeSFTPFiles()
        let recordedAfters = Mutex<[String]>([])
        let phase = Mutex(0)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9005}"#.utf8))
                case "/v1/tail":
                    let current = phase.withLock { $0 }
                    if current == 0 {
                        let json = """
                        {
                          "path": "\(Self.claudePath)",
                          "fileSize": 5000,
                          "totalRows": 12,
                          "nextSeq": 12,
                          "rows": [
                            {"seq": 10, "byteOff": 2000, "byteLen": 100, "type": "user", "role": "user", "text": "Ten"},
                            {"seq": 11, "byteOff": 2101, "byteLen": 100, "type": "assistant", "role": "assistant", "text": "Eleven"}
                          ]
                        }
                        """
                        return .init(statusCode: 200, body: Data(json.utf8))
                    } else {
                        let json = """
                        {
                          "path": "\(Self.claudePath)",
                          "fileSize": 1200,
                          "totalRows": 2,
                          "nextSeq": 2,
                          "rows": [
                            {"seq": 0, "byteOff": 0, "byteLen": 80, "type": "user", "role": "user", "text": "Reset zero"},
                            {"seq": 1, "byteOff": 81, "byteLen": 90, "type": "assistant", "role": "assistant", "text": "Reset one"}
                          ]
                        }
                        """
                        return .init(statusCode: 200, body: Data(json.utf8))
                    }
                case "/v1/since":
                    if let after = req.queryItems.first(where: { $0.name == "after" })?.value {
                        recordedAfters.withLock { $0.append(after) }
                    }
                    let step = phase.withLock { count -> Int in count += 1; return count }
                    switch step {
                    case 1:
                        // Empty delta at steady state: cursor must stay at 11 without advancing past it.
                        return .init(
                            statusCode: 200,
                            body: Data(#"{"path":"\#(Self.claudePath)","fileSize":5000,"totalRows":12,"nextSeq":12,"reset":false,"rows":[]}"#.utf8)
                        )
                    case 2:
                        // Overlapping/out-of-order response containing seq 11 again plus 12 and 13:
                        // seq 11 must be deduplicated; cursor must become 13.
                        let json = """
                        {
                          "path": "\(Self.claudePath)",
                          "fileSize": 5600,
                          "totalRows": 14,
                          "nextSeq": 14,
                          "reset": false,
                          "rows": [
                            {"seq": 13, "byteOff": 2400, "byteLen": 100, "type": "assistant", "role": "assistant", "text": "Thirteen"},
                            {"seq": 11, "byteOff": 2101, "byteLen": 100, "type": "assistant", "role": "assistant", "text": "Eleven dup"},
                            {"seq": 12, "byteOff": 2202, "byteLen": 100, "type": "user", "role": "user", "text": "Twelve"}
                          ]
                        }
                        """
                        return .init(statusCode: 200, body: Data(json.utf8))
                    case 3:
                        // File truncated/replaced -> reset: true re-tails from server.
                        return .init(
                            statusCode: 200,
                            body: Data(#"{"path":"\#(Self.claudePath)","fileSize":1200,"totalRows":2,"nextSeq":2,"reset":true,"rows":[]}"#.utf8)
                        )
                    default:
                        return .init(
                            statusCode: 200,
                            body: Data(#"{"path":"\#(Self.claudePath)","fileSize":1200,"totalRows":2,"nextSeq":2,"reset":false,"rows":[]}"#.utf8)
                        )
                    }
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: Self.claudePath,
            client: client
        )
        let files = await sftp.hostFiles()
        let initial = try #require(try await source.open(files))
        #expect(initial.count == 2)
        #expect(source.currentAfterCursor == 11)

        // Poll 1: empty
        let c1 = try await source.poll(files)
        guard case .unchanged = c1 else { Issue.record("Expected .unchanged"); return }
        #expect(source.currentAfterCursor == 11)

        // Poll 2: overlapping seq 11 + 13, 12 -> deduped & ordered as seq 12, 13
        let c2 = try await source.poll(files)
        guard case .appended(let lines2) = c2 else { Issue.record("Expected .appended"); return }
        #expect(lines2.count == 2)
        #expect(lines2.map(\.offset) == [2202, 2400])
        #expect(source.currentAfterCursor == 13)

        // Poll 3: reset: true -> fresh tail reset, cursor resets cleanly to 1
        let c3 = try await source.poll(files)
        guard case .reset(let resetLines, let replaced) = c3 else { Issue.record("Expected .reset"); return }
        #expect(replaced == true)
        #expect(resetLines.count == 2)
        #expect(source.currentAfterCursor == 1)

        // Poll 4: queries with after=1 after reset
        _ = try await source.poll(files)
        #expect(recordedAfters.withLock { $0 } == ["11", "11", "13", "1"])
        #expect(await sftp.totalCalls == 0)
    }

    @Test func agentChatStoreWiresProjectedTranscriptAndAgySwarmWithZeroSFTPReads() async throws {
        let sftp = FakeSFTPFiles()
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9006}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(Self.agyPath)",
                      "fileSize": 4096,
                      "totalRows": 2,
                      "nextSeq": 2,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": 120, "type": "USER_INPUT", "role": "user", "text": "Coordinate swarm"},
                        {"seq": 1, "byteOff": 121, "byteLen": 200, "type": "PLANNER_RESPONSE", "role": "assistant", "text": "Swarm running", "tools": [{"name": "swarm", "summary": "worker-1"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    return .init(
                        statusCode: 200,
                        body: Data(#"{"path":"\#(Self.agyPath)","fileSize":4096,"totalRows":2,"nextSeq":2,"reset":false,"rows":[]}"#.utf8)
                    )
                case "/v1/swarm":
                    let swarmJSON = """
                    {
                      "brain": "/home/dev/.gemini/antigravity-cli",
                      "swarmDir": "/home/dev/.gemini/antigravity-cli/swarm/\(Self.agyCoordinatorID)",
                      "title": "Projected live swarm",
                      "rev": 7,
                      "reset": true,
                      "head": 7,
                      "members": [
                        {
                          "name": "worker-1",
                          "conversationId": "83ccc706-d98a-4c67-86d0-94f0b02dede6",
                          "role": "Worker",
                          "status": "working",
                          "steps": 4,
                          "posts": 2,
                          "unread": 0
                        }
                      ],
                      "channels": [{"name": "general", "topic": "live"}],
                      "posts": [
                        {"seq": 1, "rev": 7, "agent": "worker-1", "text": "Streaming via /v1/swarm", "time": "2026-12-03T01:00:05Z", "kind": "note", "channel": "general"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(swarmJSON.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        let agent = Agent(
            terminalID: "term-agy-1",
            kind: ChatProgram.agy.rawValue,
            title: "Swarm Coord",
            status: .working,
            workspaceID: "w1",
            tabID: "t1",
            paneID: "w1:p1",
            cwd: "/home/dev/proj",
            revision: 1,
            agentSession: AgentSessionInfo(
                agent: ChatProgram.agy.sessionNaming.agent,
                kind: .id,
                source: ChatProgram.agy.sessionNaming.source,
                value: Self.agyCoordinatorID
            )
        )

        let adapter = try #require(ChatTranscriptAdapter.standard(for: .agy))
        let cache = VolatileChatTranscriptCache()
        let reference = ConversationReference(program: .agy, sessionID: Self.agyCoordinatorID)
        await cache.save(
            ChatCacheDocument(
                key: ChatCacheKey(hostID: Self.hostID, socketLocation: .defaultSession, reference: reference),
                adapterRevision: adapter.revision,
                transcriptPath: Self.agyPath,
                head: Data(),
                coverageStart: 0,
                coverageEnd: 0,
                reachedStart: true,
                title: nil,
                entries: [],
                savedAt: Self.nowDate
            )
        )

        var source = AgentChatSource(
            hostID: Self.hostID,
            socketLocation: .defaultSession,
            files: await sftp.hostFiles(),
            agentInfo: { agent },
            cache: cache,
            adapter: adapter
        )
        source.resolveProjectedTranscriptClient = { client }
        source.projectedSwarm = AgySwarmFollower.projectedFetcher(using: client)

        let store = AgentChatStore(
            agentID: ConsoleAgent.ID(hostID: Self.hostID, paneID: agent.paneID),
            agent: agent,
            program: .agy,
            source: source,
            dismissedLaunchNotices: ChatLaunchNoticeDismissalStore(defaults: UserDefaults(suiteName: "proj-test-\(UUID())") ?? .standard),
            timing: AgentChatStore.Timing(activeInterval: .milliseconds(25), idleInterval: .milliseconds(25)),
            now: { Self.nowDate }
        )
        let viewer = UUID()
        store.show(viewer)
        defer { store.end() }

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if store.conversation.transcript.entries.count >= 2, store.agySwarm != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        let entryTexts = store.conversation.transcript.entries.compactMap { entry -> String? in
            if case .user(let u) = entry.content { return u.text }
            if case .assistant(let a) = entry.content { return a.text }
            return nil
        }
        #expect(entryTexts == ["Coordinate swarm", "Swarm running"])
        #expect(store.agySwarm?.members.first?.name == "worker-1")
        #expect(await sftp.totalCalls == 0)
    }

    @Test func loadOlderDoesNotLeakToolUseIDsIntoLivePollOrLoopWhenPageFails() async throws {
        // 1) loadOlder isolates trailing assistant tool_use callIDs from live poll queue.
        let sftp = FakeSFTPFiles()
        let fullLiveResult = Data(
            """
            {"type":"user","uuid":"u-live","parentUuid":"a-live","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"server_live_id","content":"LIVE-TOOL-RESULT-OK"}]}}
            """.utf8
        )
        let pageClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9010}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(Self.claudePath)",
                      "fileSize": 5000,
                      "totalRows": 4,
                      "nextSeq": 4,
                      "rows": [
                        {"seq": 2, "byteOff": 300, "byteLen": 120, "type": "user", "role": "user", "tools": [{"name": "tool_result", "summary": "older res"}]},
                        {"seq": 3, "byteOff": 500, "byteLen": 150, "type": "assistant", "role": "assistant", "tools": [{"name": "bash", "summary": "echo live"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/page":
                    // Ends on seq 1 assistant tool_use whose tool_result is already at seq 2.
                    let json = """
                    {
                      "path": "\(Self.claudePath)",
                      "fileSize": 5000,
                      "totalRows": 4,
                      "before": 2,
                      "hasMore": false,
                      "rows": [
                        {"seq": 1, "byteOff": 100, "byteLen": 150, "type": "assistant", "role": "assistant", "tools": [{"name": "read_file", "summary": "old.txt"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    let json = """
                    {
                      "path": "\(Self.claudePath)",
                      "fileSize": 5500,
                      "totalRows": 5,
                      "nextSeq": 5,
                      "reset": false,
                      "rows": [
                        {"seq": 4, "byteOff": 700, "byteLen": \(fullLiveResult.count), "type": "user", "role": "user", "tools": [{"name": "tool_result", "summary": "truncated"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    return .init(statusCode: 200, body: fullLiveResult)
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: Self.claudePath,
            client: pageClient
        )
        let files = await sftp.hostFiles()
        _ = try await source.open(files)
        _ = try await source.loadOlder(files, length: nil, limit: nil)
        let liveChange = try await source.poll(files)
        guard case .appended(let appendedLines) = liveChange, let liveToolResultLine = appendedLines.first else {
            Issue.record("Expected live poll tool_result line")
            return
        }
        let parsedLive = try #require(
            try JSONSerialization.jsonObject(with: liveToolResultLine.data) as? [String: Any]
        )
        let liveMsg = try #require(parsedLive["message"] as? [String: Any])
        let liveBlocks = try #require(liveMsg["content"] as? [[String: Any]])
        // Must pair with tail seq 3's tool_use ("proj-call-4-0"), NOT older page seq 1's ("proj-call-2-0")!
        #expect(liveBlocks.first?["tool_use_id"] as? String == "proj-call-4-0")

        // 2) loadOlder failing with 500/404 marks client unavailable so reopening falls back cleanly to SFTP without looping.
        let sftpFallbackData = Data(
            #"{"type":"user","uuid":"u-sftp","parentUuid":null,"message":{"role":"user","content":"Recovered via SFTP"}}"#
                .utf8
        ) + Data([0x0A])
        await sftp.setFile(sftpFallbackData, at: Self.claudePath)
        let tailCalls = Mutex(0)
        let pageCalls = Mutex(0)

        let flakyClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9011}"#.utf8))
                case "/v1/tail":
                    tailCalls.withLock { $0 += 1 }
                    let json = """
                    {
                      "path": "\(Self.claudePath)",
                      "fileSize": 5000,
                      "totalRows": 4,
                      "nextSeq": 4,
                      "rows": [
                        {"seq": 3, "byteOff": 500, "byteLen": 100, "type": "user", "role": "user", "text": "Tail row"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/page":
                    pageCalls.withLock { $0 += 1 }
                    return .init(statusCode: 500, body: Data())
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var adapter = try #require(ChatTranscriptAdapter.standard(for: .claude))
        adapter.makeRecordSource = { sessionID, root in
            ProjectedTranscriptSource(
                program: .claude,
                sessionID: sessionID,
                transcriptRoot: root,
                explicitPath: Self.claudePath,
                client: flakyClient
            )
        }
        let reference = ConversationReference(program: .claude, sessionID: Self.claudeSessionID)
        let engine = ChatConversationEngine(
            reference: reference,
            cacheKey: ChatCacheKey(hostID: Self.hostID, socketLocation: .defaultSession, reference: reference),
            files: files,
            cache: VolatileChatTranscriptCache(),
            adapter: adapter,
            now: { Self.nowDate }
        )

        _ = await engine.open(directories: [], context: ChatProjectionContext(activity: .idle))
        let afterFailedPage = await engine.loadOlder(context: ChatProjectionContext(activity: .idle), automatic: false)
        // Reopened over SFTP immediately without repeating /v1/tail + /v1/page loop.
        #expect(tailCalls.withLock { $0 } == 1)
        #expect(pageCalls.withLock { $0 } == 1)
        let recoveredTexts = afterFailedPage.transcript.entries.compactMap { entry -> String? in
            if case .user(let msg) = entry.content { return msg.text }
            return nil
        }
        #expect(recoveredTexts == ["Recovered via SFTP"])
    }

    @Test func openAgyGatedToolCallsHydrateVerbatimForBlockedRequestMatching() async throws {
        let sftp = FakeSFTPFiles()
        let files = await sftp.hostFiles()
        let longCommand = "bash -n /tmp/script.sh && rsync -az /very/long/path/alpha/beta/gamma/delta/epsilon/zeta/eta/theta/iota/kappa/lambda/mu/nu/xi/omicron/pi/rho/sigma/tau/upsilon/phi/chi/psi/omega/src/ buildhost:/dst/ && scp /tmp/a buildhost:/tmp/b && ssh buildhost chmod +x /tmp/b"
        let rawPlanner = """
        {"step_index":12,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-04T12:00:00Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"\(longCommand)","BypassSandbox":true,"toolSummary":"Sync build"}},{"name":"ask_question","args":{"questions":[{"question":"Which target should we deploy?","options":["(Recommended) TestFlight","Local"]}]}}]}
        """
        let rawBlob = Data((rawPlanner + "\n").utf8)
        let blobRequests = Mutex(0)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9020}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(Self.agyPath)",
                      "fileSize": \(1000 + rawBlob.count),
                      "totalRows": 13,
                      "nextSeq": 13,
                      "rows": [
                        {"seq": 10, "byteOff": 400, "byteLen": 120, "type": "PLANNER_RESPONSE", "role": "assistant", "ts": "2026-12-04T11:59:00Z", "tools": [{"name": "run_command", "summary": "echo closed"}]},
                        {"seq": 11, "byteOff": 521, "byteLen": 80, "type": "GENERIC", "role": "tool", "ts": "2026-12-04T11:59:01Z", "text": "closed"},
                        {"seq": 12, "byteOff": 1000, "byteLen": \(rawBlob.count - 1), "type": "PLANNER_RESPONSE", "role": "assistant", "ts": "2026-12-04T12:00:00Z", "tools": [{"name": "run_command", "summary": "bash -n /tmp/script.sh…"}, {"name": "ask_question", "summary": "Which target?"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    blobRequests.withLock { $0 += 1 }
                    return .init(statusCode: 200, body: rawBlob)
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .agy,
            sessionID: Self.agyCoordinatorID,
            explicitPath: Self.agyPath,
            client: client
        )
        let lines = try #require(try await source.open(files))
        #expect(lines.count == 3)
        // Only the open gated tail row (seq 12) hydrates via /v1/blob; closed seq 10 does not.
        #expect(blobRequests.withLock { $0 } == 1)

        var reducer = AgyTranscriptReducer()
        reducer.append(lines)
        let transcript = reducer.transcript(ChatProjectionContext(windowStart: 0, activity: .blocked))

        // Historical closed run_command row still maps CommandLine via agyToolArgs.
        let toolTitles = transcript.entries.compactMap { entry -> String? in
            if case .tool(let tool) = entry.content { return tool.title }
            return nil
        }
        #expect(toolTitles.contains("echo closed"))

        // Open gated rows carry full untruncated CommandLine and structured questions.
        let cmdReq = try #require(transcript.pendingRequests.first { $0.toolName == "run_command" })
        #expect(cmdReq.summary == longCommand)
        let qReq = try #require(transcript.pendingRequests.first { $0.toolName == "ask_question" })
        #expect(qReq.questions.map(\.text) == ["Which target should we deploy?"])
        #expect(qReq.questions.first?.options.map(\.label) == ["TestFlight", "Local"])
    }

    @Test func hydratedOneIndexedAgyStepAlignsStepIndexSoSubsequentSynthesizedStepIsNotDropped() async throws {
        let sftp = FakeSFTPFiles()
        let files = await sftp.hostFiles()
        // Raw transcript_full.jsonl uses 1-indexed step_index (seq 12 -> step_index 13).
        let rawPlanner = """
        {"step_index":13,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-06T18:58:57Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"echo ok","toolSummary":"Echo ok"}}]}
        """
        let rawBlob = Data((rawPlanner + "\n").utf8)
        let pollPhase = Mutex(0)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9025}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(Self.agyPath)",
                      "fileSize": \(1000 + rawBlob.count),
                      "totalRows": 13,
                      "nextSeq": 13,
                      "rows": [
                        {"seq": 11, "byteOff": 500, "byteLen": 80, "type": "USER_INPUT", "role": "user", "ts": "2026-12-06T18:58:56Z", "text": "Run echo"},
                        {"seq": 12, "byteOff": 1000, "byteLen": \(rawBlob.count - 1), "type": "PLANNER_RESPONSE", "role": "assistant", "ts": "2026-12-06T18:58:57Z", "tools": [{"name": "run_command", "summary": "echo ok"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    return .init(statusCode: 200, body: rawBlob)
                case "/v1/since":
                    let step = pollPhase.withLock { v -> Int in v += 1; return v }
                    if step == 1 {
                        // seq 13 is the GENERIC result whose synthesized step_index is 13.
                        // Without alignment, raw step_index 13 on seq 12 collides and drops seq 13!
                        let json = """
                        {
                          "path": "\(Self.agyPath)",
                          "fileSize": 2000,
                          "totalRows": 15,
                          "nextSeq": 15,
                          "reset": false,
                          "rows": [
                            {"seq": 13, "byteOff": 1400, "byteLen": 90, "type": "GENERIC", "role": "tool", "ts": "2026-12-06T18:59:02Z", "text": "ok"},
                            {"seq": 14, "byteOff": 1500, "byteLen": 120, "type": "PLANNER_RESPONSE", "role": "assistant", "ts": "2026-12-06T18:59:03Z", "text": "Brief ready for accounting."}
                          ]
                        }
                        """
                        return .init(statusCode: 200, body: Data(json.utf8))
                    }
                    return .init(
                        statusCode: 200,
                        body: Data(#"{"path":"\#(Self.agyPath)","fileSize":2000,"totalRows":15,"nextSeq":15,"reset":false,"rows":[]}"#.utf8)
                    )
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .agy,
            sessionID: Self.agyCoordinatorID,
            explicitPath: Self.agyPath,
            client: client
        )
        let initial = try #require(try await source.open(files))
        var reducer = AgyTranscriptReducer()
        reducer.append(initial)
        _ = reducer.transcript(ChatProjectionContext(windowStart: 0, activity: .working))

        let change = try await source.poll(files)
        guard case .appended(let appended) = change else {
            Issue.record("Expected appended steps after gated tool completed, got \(change)")
            return
        }
        reducer.append(appended)
        let transcript = reducer.transcript(ChatProjectionContext(windowStart: 0, activity: .idle))

        // Tool at seq 12 must pair with GENERIC result at seq 13 (status .succeeded),
        // and final assistant reply at seq 14 must populate cleanly.
        let toolStatuses = transcript.entries.compactMap { entry -> ChatToolActivity.Status? in
            if case .tool(let tool) = entry.content { return tool.status }
            return nil
        }
        #expect(toolStatuses == [.succeeded])
        let assistantTexts = transcript.entries.compactMap { entry -> String? in
            if case .assistant(let msg) = entry.content { return msg.text }
            return nil
        }
        #expect(assistantTexts == ["Brief ready for accounting."])
    }

    @Test func projectedAgyBackgroundedToolResultPreservesRunningStatusAndBackgroundWork() async throws {
        let sftp = FakeSFTPFiles()
        let files = await sftp.hostFiles()
        let taskID = "\(Self.agyCoordinatorID)/task-2087"
        let pollPhase = Mutex(0)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9025}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(Self.agyPath)",
                      "fileSize": 1800,
                      "totalRows": 3,
                      "nextSeq": 3,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": 80, "type": "USER_INPUT", "role": "user", "ts": "2026-12-13T18:27:24Z", "text": "Run benchmark"},
                        {"seq": 1, "byteOff": 100, "byteLen": 180, "type": "PLANNER_RESPONSE", "role": "assistant", "ts": "2026-12-13T18:29:40Z", "tools": [{"name": "run_command", "summary": "zig build -Doptimize=ReleaseFast"}]},
                        {"seq": 2, "byteOff": 300, "byteLen": 220, "type": "GENERIC", "role": "tool", "ts": "2026-12-13T18:29:51Z", "text": "Created At: 2026-12-13T13:29:51-05:00\\nTool is running as a background task with task id: \(taskID)\\nYou will be notified when it finishes."}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    let step = pollPhase.withLock { v -> Int in v += 1; return v }
                    if step == 1 {
                        let json = """
                        {
                          "path": "\(Self.agyPath)",
                          "fileSize": 2200,
                          "totalRows": 4,
                          "nextSeq": 4,
                          "reset": false,
                          "rows": [
                            {"seq": 3, "byteOff": 600, "byteLen": 240, "type": "SYSTEM_MESSAGE", "role": "system", "ts": "2026-12-13T18:33:28Z", "text": "Task id \\"\(taskID)\\" finished with result:\\nCommand exited with status 0."}
                          ]
                        }
                        """
                        return .init(statusCode: 200, body: Data(json.utf8))
                    }
                    return .init(
                        statusCode: 200,
                        body: Data(#"{"path":"\#(Self.agyPath)","fileSize":2200,"totalRows":4,"nextSeq":4,"reset":false,"rows":[]}"#.utf8)
                    )
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .agy,
            sessionID: Self.agyCoordinatorID,
            explicitPath: Self.agyPath,
            client: client
        )
        let initial = try #require(try await source.open(files))
        var reducer = AgyTranscriptReducer()
        reducer.append(initial)
        let whileRunning = reducer.transcript(ChatProjectionContext(windowStart: 0, activity: .working))

        #expect(whileRunning.backgroundWork.count == 1)
        #expect(whileRunning.backgroundWork.first?.state == .running)
        let runningToolStatus = whileRunning.entries.compactMap { entry -> ChatToolActivity.Status? in
            if case .tool(let tool) = entry.content { return tool.status }
            return nil
        }
        #expect(runningToolStatus == [.started])

        let change = try await source.poll(files)
        guard case .appended(let appended) = change else {
            Issue.record("Expected task completion system message, got \(change)")
            return
        }
        reducer.append(appended)
        let afterFinish = reducer.transcript(ChatProjectionContext(windowStart: 0, activity: .idle))
        #expect(afterFinish.backgroundWork.first?.state == .completed)
        let finishedToolStatus = afterFinish.entries.compactMap { entry -> ChatToolActivity.Status? in
            if case .tool(let tool) = entry.content { return tool.status }
            return nil
        }
        #expect(finishedToolStatus == [.succeeded])
    }

    @Test func returningToFollowedProcessBoundChatPollsTranscriptBeforeSlowProcessEvidenceCheck() async throws {
        let sftp = FakeSFTPFiles()
        let events = Mutex<[String]>([])
        let pollCount = Mutex(0)

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9026}"#.utf8))
                case "/v1/tail":
                    events.withLock { $0.append("tail") }
                    let json = """
                    {
                      "path": "\(Self.agyPath)",
                      "fileSize": 500,
                      "totalRows": 1,
                      "nextSeq": 1,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": 120, "type": "PLANNER_RESPONSE", "role": "assistant", "text": "PR #930 merged"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    let count = pollCount.withLock { v -> Int in v += 1; return v }
                    events.withLock { $0.append("since-\(count)") }
                    if count == 1 {
                        let json = """
                        {
                          "path": "\(Self.agyPath)",
                          "fileSize": 1000,
                          "totalRows": 2,
                          "nextSeq": 2,
                          "reset": false,
                          "rows": [
                            {"seq": 1, "byteOff": 121, "byteLen": 140, "type": "PLANNER_RESPONSE", "role": "assistant", "text": "Accounting brief ready"}
                          ]
                        }
                        """
                        return .init(statusCode: 200, body: Data(json.utf8))
                    }
                    return .init(
                        statusCode: 200,
                        body: Data(#"{"path":"\#(Self.agyPath)","fileSize":1000,"totalRows":2,"nextSeq":2,"reset":false,"rows":[]}"#.utf8)
                    )
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        let agent = Agent(
            terminalID: "term-agy-revisit",
            kind: ChatProgram.agy.rawValue,
            title: "dealer-credit",
            status: .idle,
            workspaceID: "w1",
            tabID: "t1",
            paneID: "w1:p2",
            cwd: "/home/dev/proj",
            revision: 1,
            agentSession: nil
        )
        let adapter = try #require(ChatTranscriptAdapter.standard(for: .agy))
        let cache = VolatileChatTranscriptCache()
        let reference = ConversationReference(program: .agy, sessionID: Self.agyCoordinatorID)
        await cache.save(
            ChatCacheDocument(
                key: ChatCacheKey(hostID: Self.hostID, socketLocation: .defaultSession, reference: reference, coreScope: "cmux/test"),
                adapterRevision: adapter.revision,
                transcriptPath: Self.agyPath,
                head: Data(),
                coverageStart: 0,
                coverageEnd: 0,
                reachedStart: true,
                title: nil,
                entries: [],
                savedAt: Self.nowDate
            )
        )

        var source = AgentChatSource(
            hostID: Self.hostID,
            socketLocation: .defaultSession,
            files: await sftp.hostFiles(),
            agentInfo: { agent },
            cache: cache,
            adapter: adapter,
            sessionEvidence: {
                events.withLock { $0.append("evidence") }
                return .bound(sessionID: Self.agyCoordinatorID, transcriptRoot: nil, directory: "/home/dev/proj")
            },
            coreScope: "cmux/test"
        )
        source.resolveProjectedTranscriptClient = { client }

        let store = AgentChatStore(
            agentID: ConsoleAgent.ID(hostID: Self.hostID, paneID: agent.paneID),
            agent: agent,
            program: .agy,
            source: source,
            dismissedLaunchNotices: ChatLaunchNoticeDismissalStore(defaults: UserDefaults(suiteName: "proj-revisit-\(UUID())") ?? .standard),
            timing: AgentChatStore.Timing(activeInterval: .seconds(60), idleInterval: .seconds(60)),
            now: { Self.nowDate }
        )
        defer { store.end() }

        // Initial bind + open via step().
        await store.step()
        #expect(store.conversation.transcript.entries.count == 1)

        // Simulate hiding Chat (switching to Terminal) and returning to Chat via show().
        // Keep the background loop suspended so step() drives every beat deterministically.
        store.suspend()
        let viewer = UUID()
        store.show(viewer)
        store.hide(viewer)
        events.withLock { $0.removeAll() }

        store.show(viewer)
        await store.step()

        let recordedEvents = events.withLock { $0 }
        #expect(recordedEvents == ["since-1"])
        let texts = store.conversation.transcript.entries.compactMap { entry -> String? in
            if case .assistant(let msg) = entry.content { return msg.text }
            return nil
        }
        #expect(texts == ["PR #930 merged", "Accounting brief ready"])

        // Next beat confirms process evidence without deferring again.
        await store.step()
        let afterSecondBeat = events.withLock { $0 }
        #expect(afterSecondBeat.contains("evidence"))
    }

    @Test func abortedClaudeToolUseDoesNotPoisonSubsequentToolResultPairingAndBlobHydration() async throws {
        let sftp = FakeSFTPFiles()
        let testPath = "/home/dev/.claude/projects/-home-dev-proj/aborted-tool-\(UUID().uuidString).jsonl"
        let secondFullOutput = "file-a.swift\nfile-b.swift\n"
        let escapedOutput = secondFullOutput.replacingOccurrences(of: "\n", with: "\\n")
        let rawSecondToolResult = Data(
            """
            {"type":"user","uuid":"raw-u-3","parentUuid":"raw-a-2","timestamp":"2026-12-03T01:00:05Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"server_real_second_call","content":"\(escapedOutput)"}]}}
            """.utf8
        )

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9100}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(testPath)",
                      "fileSize": 2000,
                      "totalRows": 4,
                      "nextSeq": 4,
                      "rows": [
                        {
                          "seq": 0,
                          "byteOff": 100,
                          "byteLen": 150,
                          "type": "assistant",
                          "role": "assistant",
                          "ts": "2026-12-03T01:00:00Z",
                          "text": "",
                          "tools": [{"name": "Bash", "summary": "sleep 999"}]
                        },
                        {
                          "seq": 1,
                          "byteOff": 260,
                          "byteLen": 100,
                          "type": "user",
                          "role": "user",
                          "ts": "2026-12-03T01:00:02Z",
                          "text": "Never mind, run ls instead"
                        },
                        {
                          "seq": 2,
                          "byteOff": 400,
                          "byteLen": 150,
                          "type": "assistant",
                          "role": "assistant",
                          "ts": "2026-12-03T01:00:03Z",
                          "text": "",
                          "tools": [{"name": "Bash", "summary": "ls -la"}]
                        },
                        {
                          "seq": 3,
                          "byteOff": 900,
                          "byteLen": \(rawSecondToolResult.count),
                          "type": "user",
                          "role": "user",
                          "ts": "2026-12-03T01:00:05Z",
                          "text": "",
                          "tools": [{"name": "tool_result", "summary": "file-a.swift"}]
                        }
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    let offsetQuery = req.queryItems.first(where: { $0.name == "offset" })?.value
                    if offsetQuery == "900" {
                        return .init(statusCode: 200, body: rawSecondToolResult)
                    }
                    return .init(statusCode: 404, body: Data())
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: testPath,
            client: client
        )
        let files = await sftp.hostFiles()
        let lines = try #require(try await source.open(files))

        var reducer = ClaudeTranscriptReducer(role: .main)
        reducer.append(lines)
        let transcript = reducer.transcript(ChatProjectionContext(windowStart: 0, activity: .idle))

        let tools = transcript.entries.compactMap { entry -> ChatToolActivity? in
            if case .tool(let activity) = entry.content { return activity }
            return nil
        }
        #expect(tools.count == 2)
        #expect(tools[0].status != .succeeded)
        #expect(tools[0].output == nil)
        #expect(tools[1].status == .succeeded)
        #expect(tools[1].output?.offset == 900)

        let hydratedLine = try #require(
            try await source.line(
                at: ChatOutputReference(offset: 900, length: rawSecondToolResult.count),
                files: files
            )
        )
        let hydratedObj = try #require(
            try JSONSerialization.jsonObject(with: hydratedLine.data) as? [String: Any]
        )
        let message = try #require(hydratedObj["message"] as? [String: Any])
        let content = try #require(message["content"] as? [[String: Any]])
        #expect(content.first?["tool_use_id"] as? String == "proj-call-3-0")
    }

    @Test func claudeSeqJumpWindowResetsAndBoundedQueueClearOrCapPendingToolUseIDs() async throws {
        var queue = ProjectedTranscriptSource.BoundedToolUseQueue(capacity: 256)
        for i in 0..<300 {
            queue.enqueue("call-\(i)", seq: i)
        }
        #expect(queue.count == 256)
        #expect(queue.dequeue() == "call-0")
        #expect(queue.count == 255)
        queue.removeAll(whereSeqLessThan: 10)
        #expect(queue.count == 246)
        #expect(queue.dequeue() == "call-10")
        queue.removeAll()
        #expect(queue.isEmpty)
        #expect(queue.dequeue() == nil)

        let sftp = FakeSFTPFiles()
        let testPath = "/home/dev/.claude/projects/-home-dev-proj/seq-jump-\(UUID().uuidString).jsonl"
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9101}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(testPath)",
                      "fileSize": 1000,
                      "totalRows": 2,
                      "nextSeq": 2,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": 80, "type": "user", "role": "user", "text": "Start"},
                        {"seq": 1, "byteOff": 100, "byteLen": 120, "type": "assistant", "role": "assistant", "text": "", "tools": [{"name": "Bash", "summary": "orphan-cmd"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    // Seq jumps from 1 to 5 (missing seq 2..4); pending ID from seq 1 must be cleared.
                    let json = """
                    {
                      "path": "\(testPath)",
                      "fileSize": 1500,
                      "totalRows": 6,
                      "nextSeq": 6,
                      "reset": false,
                      "rows": [
                        {"seq": 5, "byteOff": 500, "byteLen": 100, "type": "user", "role": "user", "text": "", "tools": [{"name": "tool_result", "summary": "after-jump"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: testPath,
            client: client
        )
        let files = await sftp.hostFiles()
        _ = try #require(try await source.open(files))

        if case .projected(let stateBeforeJump) = source.mode {
            #expect(stateBeforeJump.pendingClaudeToolUseIDs.count == 1)
        } else {
            Issue.record("Expected projected mode")
        }

        guard case .appended(let appended) = try await source.poll(files) else {
            Issue.record("Expected appended rows after seq jump")
            return
        }
        let lineJSON = try #require(try JSONSerialization.jsonObject(with: appended[0].data) as? [String: Any])
        let msg = try #require(lineJSON["message"] as? [String: Any])
        let content = try #require(msg["content"] as? [[String: Any]])
        #expect(content.first?["tool_use_id"] as? String == "proj-call-5-0")

        var dropSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: testPath,
            client: client
        )
        _ = try #require(try await dropSource.open(files))
        dropSource.dropWindow(before: 100)
        if case .projected(let afterDrop) = dropSource.mode {
            #expect(afterDrop.pendingClaudeToolUseIDs.count == 1)
        } else {
            Issue.record("Expected projected mode after dropWindow")
        }

        var detachSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: testPath,
            client: client
        )
        _ = try #require(try await detachSource.open(files))
        detachSource.detachTail(at: 100)
        if case .projected(let afterDetach) = detachSource.mode {
            #expect(afterDetach.pendingClaudeToolUseIDs.isEmpty)
            #expect(afterDetach.lastTailConvertedSeq == 0)
        } else {
            Issue.record("Expected projected mode after detachTail")
        }
    }

    @Test func projectedStateRetainsBoundedMetadataWithoutBreakingScrolledUpHistory() async throws {
        let sftp = FakeSFTPFiles()
        let testPath = "/home/dev/.claude/projects/-home-dev-proj/bounded-meta-\(UUID().uuidString).jsonl"
        let makeRowsJSON: @Sendable (Range<Int>) -> String = { seqs in
            seqs.map { seq in
                let off = seq * 100
                if seq % 2 == 0 {
                    return #"{"seq":\#(seq),"byteOff":\#(off),"byteLen":80,"type":"assistant","role":"assistant","text":"","tools":[{"name":"Bash","summary":"cmd-\#(seq)"}]}"#
                } else {
                    return #"{"seq":\#(seq),"byteOff":\#(off),"byteLen":80,"type":"user","role":"user","text":"","tools":[{"name":"tool_result","summary":"out-\#(seq)"}]}"#
                }
            }.joined(separator: ",")
        }

        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9102}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(testPath)",
                      "fileSize": 3000,
                      "totalRows": 10,
                      "nextSeq": 10,
                      "hasMore": true,
                      "rows": [\(makeRowsJSON(6..<10))]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    let json = """
                    {
                      "path": "\(testPath)",
                      "fileSize": 4000,
                      "totalRows": 16,
                      "nextSeq": 16,
                      "reset": false,
                      "rows": [\(makeRowsJSON(10..<16))]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/page":
                    let json = """
                    {
                      "path": "\(testPath)",
                      "fileSize": 4000,
                      "totalRows": 16,
                      "before": 6,
                      "hasMore": false,
                      "rows": [\(makeRowsJSON(0..<6))]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        var source = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: testPath,
            client: client,
            maxRetainedRows: 6
        )
        let files = await sftp.hostFiles()
        _ = try #require(try await source.open(files))
        _ = try await source.poll(files)

        // Forward polling evicts oldest rows once total exceeds maxRetainedRows (6).
        if case .projected(let stateAfterPoll) = source.mode {
            #expect(stateAfterPoll.rowsBySeq.count == 6)
            #expect(stateAfterPoll.rawByteLengthsByOffset.count == 6)
            #expect(stateAfterPoll.rowsBySeq.keys.sorted() == [10, 11, 12, 13, 14, 15])
        } else {
            Issue.record("Expected projected mode after poll")
        }

        // Backward paging retains the scrolled-up older rows (0..<6) instead of evicting them.
        guard case .lines(let older) = try await source.loadOlder(files, length: nil, limit: nil) else {
            Issue.record("Expected older lines")
            return
        }
        #expect(older.count == 6)
        if case .projected(let stateAfterPage) = source.mode {
            #expect(stateAfterPage.rowsBySeq.count == 6)
            #expect(stateAfterPage.rawByteLengthsByOffset.count == 6)
            #expect(stateAfterPage.rowsBySeq.keys.sorted() == [0, 1, 2, 3, 4, 5])
            // Older tool_result at seq 1 (byteOff 100) still has its synthesized ID retained.
            #expect(stateAfterPage.synthesizedToolUseIDsByOffset[100] == ["proj-call-1-0"])
        } else {
            Issue.record("Expected projected mode after loadOlder")
        }

        // Polling new live rows while scrolled up evicts middle rows from rowsBySeq/rawByteLengthsByOffset
        // while keeping synthesizedToolUseIDsByOffset intact until dropWindow/detachTail, for both
        // synthesized IDs (seq 3, offset 300) and real hydrated Bash IDs (seq 7, offset 700).
        let rawOlderResult = Data(
            #"{"type":"user","uuid":"u3","parentUuid":"a2","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"raw-old-id","content":"older-output"}]}}"#.utf8
        )
        let rawHydratedBashCall = Data(
            #"{"type":"assistant","uuid":"a6","parentUuid":"u5","message":{"id":"m6","role":"assistant","content":[{"type":"tool_use","id":"real-hydrated-bash-99","name":"Bash","input":{"command":"ls"}}]}}"#.utf8
        )
        let rawHydratedBashResult = Data(
            #"{"type":"user","uuid":"u7","parentUuid":"a6","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"real-hydrated-bash-99","content":"hydrated-output"}]}}"#.utf8
        )
        let scrollPath = "/home/dev/.claude/projects/-home-dev-proj/scroll-meta-\(UUID().uuidString).jsonl"
        let scrollClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9103}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {"path":"\(scrollPath)","fileSize":4000,"totalRows":7,"nextSeq":7,"hasMore":true,"rows":[{"seq":6,"byteOff":600,"byteLen":\(rawHydratedBashCall.count),"type":"assistant","role":"assistant","text":"","tools":[{"name":"Bash","summary":"ls"}]}]}
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/page":
                    let json = """
                    {"path":"\(scrollPath)","fileSize":4000,"totalRows":7,"before":6,"hasMore":false,"rows":[\(makeRowsJSON(0..<6))]}
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    let after = req.queryItems.first(where: { $0.name == "after" })?.value
                    if after == "6" {
                        let json = """
                        {"path":"\(scrollPath)","fileSize":4200,"totalRows":8,"nextSeq":8,"reset":false,"rows":[{"seq":7,"byteOff":700,"byteLen":\(rawHydratedBashResult.count),"type":"user","role":"user","text":"","tools":[{"name":"tool_result","summary":"hydrated-output"}]}]}
                        """
                        return .init(statusCode: 200, body: Data(json.utf8))
                    }
                    let json = """
                    {"path":"\(scrollPath)","fileSize":4600,"totalRows":12,"nextSeq":12,"reset":false,"rows":[\(makeRowsJSON(8..<12))]}
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    let offset = req.queryItems.first(where: { $0.name == "offset" })?.value
                    if offset == "600" { return .init(statusCode: 200, body: rawHydratedBashCall) }
                    if offset == "700" { return .init(statusCode: 200, body: rawHydratedBashResult) }
                    return .init(statusCode: 200, body: rawOlderResult)
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        var scrollSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: scrollPath,
            client: scrollClient,
            pageLimit: 6,
            maxRetainedRows: 6
        )
        _ = try #require(try await scrollSource.open(files))
        _ = try await scrollSource.poll(files) // seq 7 result pairs with hydrated "real-hydrated-bash-99"
        _ = try await scrollSource.loadOlder(files, length: nil, limit: nil) // seq 0..<6; evicts 6 & 7 from rowsBySeq
        _ = try await scrollSource.poll(files) // seq 8..<12; evicts middle seq 3, 4, 5 from rowsBySeq

        if case .projected(let afterScrollPoll) = scrollSource.mode {
            #expect(afterScrollPoll.rowsBySeq.count == 6)
            #expect(afterScrollPoll.rawByteLengthsByOffset.count == 6)
            #expect(afterScrollPoll.rowsBySeq[3] == nil)
            #expect(afterScrollPoll.rowsBySeq[7] == nil)
        } else {
            Issue.record("Expected projected mode after scroll poll")
        }

        // Synthesized ID for middle-evicted seq 3 (offset 300) stays exact.
        let synthHydrated = try #require(
            try await scrollSource.line(
                at: ChatOutputReference(offset: 300, length: rawOlderResult.count),
                files: files
            )
        )
        let synthJSON = try #require(try JSONSerialization.jsonObject(with: synthHydrated.data) as? [String: Any])
        let synthContent = try #require((synthJSON["message"] as? [String: Any])?["content"] as? [[String: Any]])
        #expect(synthContent.first?["tool_use_id"] as? String == "proj-call-3-0")

        // Real ID for middle-evicted hydrated Bash call at seq 7 (offset 700) stays exact (not rewritten to proj-call-*).
        let realHydrated = try #require(
            try await scrollSource.line(
                at: ChatOutputReference(offset: 700, length: rawHydratedBashResult.count),
                files: files
            )
        )
        let realJSON = try #require(try JSONSerialization.jsonObject(with: realHydrated.data) as? [String: Any])
        let realContent = try #require((realJSON["message"] as? [String: Any])?["content"] as? [[String: Any]])
        #expect(realContent.first?["tool_use_id"] as? String == "real-hydrated-bash-99")

        // dropWindow prunes synthesizedToolUseIDsByOffset entries below the cutoff even for rows already evicted from rowsBySeq.
        scrollSource.dropWindow(before: 800)
        if case .projected(let afterTrim) = scrollSource.mode {
            #expect(afterTrim.synthesizedToolUseIDsByOffset[300] == nil)
            #expect(afterTrim.synthesizedToolUseIDsByOffset[700] == nil)
        } else {
            Issue.record("Expected projected mode after dropWindow")
        }
    }

    @Test func malformedIntMaxSeqFallsBackWithoutOverflowAndQueueOverflowPreserves257ToolAlignment() async throws {
        let sftp = FakeSFTPFiles()
        let malformedPath = "/home/dev/.claude/projects/-home-dev-proj/malformed-max-seq-\(UUID().uuidString).jsonl"
        await sftp.setFile(
            Data(#"{"type":"user","uuid":"u0","parentUuid":null,"message":{"role":"user","content":"fallback"}}"# .utf8) + Data([0x0A]),
            at: malformedPath
        )
        let maxSeqClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9104}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(malformedPath)",
                      "fileSize": 200,
                      "totalRows": 2,
                      "nextSeq": 2,
                      "rows": [
                        {"seq": \(Int.max), "byteOff": 0, "byteLen": 99, "type": "user", "role": "user", "text": "a"},
                        {"seq": \(Int.max), "byteOff": 100, "byteLen": 99, "type": "user", "role": "user", "text": "b"}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        var malformedSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: malformedPath,
            client: maxSeqClient
        )
        let files = await sftp.hostFiles()
        let fallbackLines = try #require(try await malformedSource.open(files))
        #expect(!malformedSource.isUsingProjectedIndex)
        #expect(fallbackLines.count == 1)

        // Case 1: Hydrated assistant with 257 real Bash tool_use IDs triggers lossless SFTP fallback instead of dropping real-256.
        let hydratedAssistantBlocks = (0..<257).map {
            #"{"type":"tool_use","id":"real-\#($0)","name":"Bash","input":{"command":"cmd-\#($0)"}}"#
        }.joined(separator: ",")
        let rawHydratedAssistantLine =
            #"{"type":"assistant","uuid":"a0","parentUuid":null,"message":{"id":"m0","role":"assistant","content":[\#(hydratedAssistantBlocks)]}}"#
        let rawSplitResult1Blocks = (0..<256).map {
            #"{"type":"tool_result","tool_use_id":"real-\#($0)","content":"out-\#($0)"}"#
        }.joined(separator: ",")
        let rawSplitResult1Line =
            #"{"type":"user","uuid":"u1","parentUuid":"a0","message":{"role":"user","content":[\#(rawSplitResult1Blocks)]}}"#
        let rawSplitResult2Line =
            #"{"type":"user","uuid":"u2","parentUuid":"u1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"real-256","content":"out-256"}]}}"#
        let fullRawTranscript = Data((rawHydratedAssistantLine + "\n" + rawSplitResult1Line + "\n" + rawSplitResult2Line + "\n").utf8)

        let hydratedOverflowPath = "/home/dev/.claude/projects/-home-dev-proj/hydrated-overflow-257-\(UUID().uuidString).jsonl"
        await sftp.setFile(fullRawTranscript, at: hydratedOverflowPath)
        let toolUsesJSON = (0..<257).map { #"{"name":"Bash","summary":"cmd-\#($0)"}"# }.joined(separator: ",")
        let hydratedOverflowClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9105}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(hydratedOverflowPath)",
                      "fileSize": \(fullRawTranscript.count),
                      "totalRows": 1,
                      "nextSeq": 1,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": \(rawHydratedAssistantLine.utf8.count), "type": "assistant", "role": "assistant", "text": "", "tools": [\(toolUsesJSON)]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/blob":
                    return .init(statusCode: 200, body: Data(rawHydratedAssistantLine.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        var hydratedOverflowSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: hydratedOverflowPath,
            client: hydratedOverflowClient
        )
        let hydratedFallbackLines = try #require(try await hydratedOverflowSource.open(files))
        #expect(!hydratedOverflowSource.isUsingProjectedIndex)
        #expect(hydratedFallbackLines.count == 3)
        let lastResultObj = try #require(try JSONSerialization.jsonObject(with: hydratedFallbackLines[2].data) as? [String: Any])
        let lastResultMsg = try #require(lastResultObj["message"] as? [String: Any])
        let lastResultBlocks = try #require(lastResultMsg["content"] as? [[String: Any]])
        #expect(lastResultBlocks.first?["tool_use_id"] as? String == "real-256")

        // Case 2: Compact assistant with 257 calls and split 256+1 results also falls back losslessly to SFTP.
        let compactOverflowPath = "/home/dev/.claude/projects/-home-dev-proj/compact-overflow-257-\(UUID().uuidString).jsonl"
        await sftp.setFile(fullRawTranscript, at: compactOverflowPath)
        let compactResults256 = (0..<256).map { #"{"name":"tool_result","summary":"out-\#($0)"}"# }.joined(separator: ",")
        let compactOverflowClient = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9107}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(compactOverflowPath)",
                      "fileSize": \(fullRawTranscript.count),
                      "totalRows": 3,
                      "nextSeq": 3,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": \(rawHydratedAssistantLine.utf8.count), "type": "assistant", "role": "assistant", "text": "", "tools": [\(toolUsesJSON)]},
                        {"seq": 1, "byteOff": \(rawHydratedAssistantLine.utf8.count + 1), "byteLen": \(rawSplitResult1Line.utf8.count), "type": "user", "role": "user", "text": "", "tools": [\(compactResults256)]},
                        {"seq": 2, "byteOff": \(rawHydratedAssistantLine.utf8.count + rawSplitResult1Line.utf8.count + 2), "byteLen": \(rawSplitResult2Line.utf8.count), "type": "user", "role": "user", "text": "", "tools": [{"name":"tool_result","summary":"out-256"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )
        var compactOverflowSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: compactOverflowPath,
            client: compactOverflowClient
        )
        let compactFallbackLines = try #require(try await compactOverflowSource.open(files))
        #expect(!compactOverflowSource.isUsingProjectedIndex)
        #expect(compactFallbackLines.count == 3)
        let compactLastObj = try #require(try JSONSerialization.jsonObject(with: compactFallbackLines[2].data) as? [String: Any])
        let compactLastMsg = try #require(compactLastObj["message"] as? [String: Any])
        let compactLastBlocks = try #require(compactLastMsg["content"] as? [[String: Any]])
        #expect(compactLastBlocks.first?["tool_use_id"] as? String == "real-256")
    }

    @Test func parallelClaudeToolCallsSurviveDropWindowAndDetachTailBeforeResultsArrive() async throws {
        let sftp = FakeSFTPFiles()
        let files = await sftp.hostFiles()
        let testPath = "/home/dev/.claude/projects/-home-dev-proj/parallel-trim-\(UUID().uuidString).jsonl"
        let client = ProjectedTranscriptClient(
            transport: .bridge { req in
                switch req.path {
                case "/v1/health":
                    return .init(statusCode: 200, body: Data(#"{"ok":true,"version":1,"pid":9106}"#.utf8))
                case "/v1/tail":
                    let json = """
                    {
                      "path": "\(testPath)",
                      "fileSize": 600,
                      "totalRows": 3,
                      "nextSeq": 3,
                      "rows": [
                        {"seq": 0, "byteOff": 0, "byteLen": 80, "type": "user", "role": "user", "text": "Run A and B"},
                        {"seq": 1, "byteOff": 100, "byteLen": 100, "type": "assistant", "role": "assistant", "text": "", "tools": [{"name": "Bash", "summary": "cmd-A"}]},
                        {"seq": 2, "byteOff": 220, "byteLen": 100, "type": "assistant", "role": "assistant", "text": "", "tools": [{"name": "Bash", "summary": "cmd-B"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                case "/v1/since":
                    let json = """
                    {
                      "path": "\(testPath)",
                      "fileSize": 1000,
                      "totalRows": 5,
                      "nextSeq": 5,
                      "reset": false,
                      "rows": [
                        {"seq": 3, "byteOff": 340, "byteLen": 100, "type": "user", "role": "user", "text": "", "tools": [{"name": "tool_result", "summary": "out-A"}]},
                        {"seq": 4, "byteOff": 460, "byteLen": 100, "type": "user", "role": "user", "text": "", "tools": [{"name": "tool_result", "summary": "out-B"}]}
                      ]
                    }
                    """
                    return .init(statusCode: 200, body: Data(json.utf8))
                default:
                    return .init(statusCode: 404, body: Data())
                }
            }
        )

        func extractToolResultID(_ line: ChatLine) throws -> String? {
            let obj = try JSONSerialization.jsonObject(with: line.data) as? [String: Any]
            let msg = obj?["message"] as? [String: Any]
            let content = msg?["content"] as? [[String: Any]]
            return content?.first?["tool_use_id"] as? String
        }

        // Case 1: dropWindow trims seq 0 while retaining parallel calls at seq 1 & 2, then poll delivers results at seq 3 & 4.
        var trimSource = ProjectedTranscriptSource(
            program: .claude,
            sessionID: Self.claudeSessionID,
            explicitPath: testPath,
            client: client
        )
        _ = try #require(try await trimSource.open(files))
        trimSource.dropWindow(before: 100)
        guard case .appended(let polled) = try await trimSource.poll(files) else {
            Issue.record("Expected polled tool results after dropWindow")
            return
        }
        #expect(polled.count == 2)
        #expect(try extractToolResultID(polled[0]) == "proj-call-2-0")
        #expect(try extractToolResultID(polled[1]) == "proj-call-3-0")

        // Case 2: detachTail drops already-delivered results at offset 340, retaining seq 1 & 2, then loadNewer re-delivers seq 3 & 4.
        trimSource.detachTail(at: 340)
        let reloaded = try #require(try await trimSource.loadNewer(files, length: 1024, until: 1000))
        #expect(reloaded.count == 2)
        #expect(try extractToolResultID(reloaded[0]) == "proj-call-2-0")
        #expect(try extractToolResultID(reloaded[1]) == "proj-call-3-0")
    }
}
