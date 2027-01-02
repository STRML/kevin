import Foundation
import Testing

@testable import Heeler

@Suite("Chat search and cross-transcript search")
struct ChatSearchTests {
    private func makeRow(
        _ rawID: String,
        _ content: ChatRow.Content
    ) -> ChatRow {
        ChatRow(id: .entry(ChatEntryID(rawID)), content: content, revision: 1, topSpacing: 0)
    }

    private func makeEntry(
        _ rawID: String,
        offset: UInt64,
        _ content: ChatEntry.Content
    ) -> ChatEntry {
        ChatEntry(id: ChatEntryID(rawID), sourceOffset: offset, content: content)
    }

    @Test func findsMatchesAcrossMessagesCodeBlocksToolOutputsAndPlans() {
        let codeBlock = ChatMarkdownBlock(
            kind: .code(language: "swift"),
            content: AttributedString("let tokenValue = fetchToken()"),
            text: "let tokenValue = fetchToken()")
        let proseBlock = ChatMarkdownBlock(
            kind: .paragraph,
            content: AttributedString("Checking token refresh path."),
            text: "Checking token refresh path.")
        let tool = ChatToolActivity(
            kind: .command,
            name: "Bash",
            title: "grep token /var/empty",
            subtitle: "scan",
            status: .succeeded,
            preview: ChatToolPreview(text: "found TokenMatch on line 12", isTruncated: false))
        let rows: [ChatRow] = [
            makeRow("1", .user(ChatUserMessage(text: "Investigate token leak"))),
            makeRow("2", .assistant(source: "", blocks: [proseBlock, codeBlock])),
            makeRow("3", .tool(tool)),
            makeRow("4", .plan(ChatPlan(text: "Rotate TOKEN keys", status: .succeeded), blocks: [])),
            makeRow("5", .notice(ChatNotice(kind: .error, title: "Token expired", detail: "retry"))),
        ]

        let result = ChatFindEngine.search(query: "token", in: rows)
        #expect(!result.isTruncated)
        #expect(result.matches.count == 8)
        #expect(result.matchingRowIDs.count == 5)
        #expect(result.matches[0].field == .message)
        #expect(result.matches[1].field == .message)
        #expect(result.matches[2].field == .code)
        #expect(result.matches[3].field == .code)
        #expect(result.matches[4].field == .toolTitle)
        #expect(result.matches[5].field == .toolOutput)
        #expect(result.matches[6].field == .plan)
        #expect(result.matches[7].field == .notice)

        let row2Matches = result.matches(in: .entry(ChatEntryID("2")))
        #expect(row2Matches.map(\.matchIndex) == [0, 1, 2])
    }

    @Test func entrySearchClassifiesFencedCodeBlocksAsCode() {
        let md = """
        Here is prose with needle one.
        ```swift
        let x = "needle two"
        ```
        Trailing prose with needle three.
        """
        let entries = [makeEntry("e1", offset: 128, .assistant(ChatAssistantMessage(text: md)))]
        let result = ChatFindEngine.search(query: "needle", in: entries)
        #expect(result.matches.map(\.field) == [.message, .code, .message])
        #expect(result.matches.map(\.matchIndex) == [0, 1, 2])
        #expect(result.matches.allSatisfy { $0.entryID == ChatEntryID("e1") })
    }

    @Test func boundsResultsAndReportsTruncation() {
        let repeated = String(repeating: "match ", count: 40)
        let rows = [makeRow("1", .user(ChatUserMessage(text: repeated)))]

        let result = ChatFindEngine.search(query: "match", in: rows, maxMatches: 10)
        #expect(result.isTruncated)
        #expect(result.matches.count == 10)
        #expect(result.matches.map(\.id) == Array(0..<10))
    }

    @Test func handlesUnicodeEmojiDiacriticsAndSurrogateSafeSnippets() throws {
        let text = "Prefix 😀😀 café résumé 🚀 needle 🚲 suffix " + String(repeating: "😀", count: 60)
        let rows = [makeRow("u1", .user(ChatUserMessage(text: text)))]

        let cafe = ChatFindEngine.search(query: "CAFE", in: rows)
        #expect(cafe.matches.count == 1)
        let match = try #require(cafe.matches.first)
        #expect(!match.snippet.unicodeScalars.contains("\u{FFFD}"))
        let attr = match.attributedSnippet()
        #expect(String(attr.characters) == match.snippet)
        #expect(match.snippetHighlight.lowerBound >= 0)
        #expect(match.snippetHighlight.upperBound <= match.snippet.utf16.count)
    }

    @Test func whitespaceOnlyQueriesReturnEmptyAndNeverLoop() {
        let rows = [makeRow("1", .user(ChatUserMessage(text: "hello world")))]
        #expect(ChatFindEngine.search(query: "", in: rows) == .empty)
        #expect(ChatFindEngine.search(query: "   \n\t ", in: rows) == .empty)
    }

    @MainActor
    @Test func findStateWrapsNavigationAndPreservesSelectionAcrossRowUpdates() {
        let rows = [
            makeRow("1", .user(ChatUserMessage(text: "alpha one"))),
            makeRow("2", .user(ChatUserMessage(text: "alpha two"))),
            makeRow("3", .user(ChatUserMessage(text: "alpha three"))),
        ]
        let state = ChatFindState()
        state.present()
        state.updateQuery("alpha", rows: rows)
        #expect(state.counterText == "3 / 3")
        #expect(state.currentMatch?.rowID == .entry(ChatEntryID("3")))

        #expect(state.nextMatch()?.rowID == .entry(ChatEntryID("1")))
        #expect(state.counterText == "1 / 3")
        #expect(state.previousMatch()?.rowID == .entry(ChatEntryID("3")))

        state.selectMatch(at: 1)
        #expect(state.currentMatch?.rowID == .entry(ChatEntryID("2")))
        let updatedRows = rows + [makeRow("4", .user(ChatUserMessage(text: "alpha four")))]
        state.updateRows(updatedRows)
        #expect(state.currentMatch?.rowID == .entry(ChatEntryID("2")))
        #expect(state.counterText == "2 / 4")

        state.dismiss()
        #expect(!state.isPresented)
        #expect(state.query.isEmpty)
        #expect(state.totalMatches == 0)
    }

    @Test func findEngineSearchesFiveThousandRowsQuickly() {
        var rows: [ChatRow] = []
        rows.reserveCapacity(5_000)
        for index in 0..<5_000 {
            let marker = index % 500 == 0 ? "TargetNeedleSymbol" : "routine output line \(index)"
            let content: ChatRow.Content = index.isMultiple(of: 2)
                ? .user(ChatUserMessage(text: "Turn \(index): \(marker)"))
                : .tool(ChatToolActivity(
                    kind: .command, name: "Bash", title: "run \(index)", status: .succeeded,
                    preview: ChatToolPreview(text: String(repeating: "abc ", count: 20) + marker, isTruncated: false)))
            rows.append(makeRow("\(index)", content))
        }
        let start = ContinuousClock.now
        let result = ChatFindEngine.search(query: "targetneedlesymbol", in: rows)
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        print("PERF chat.find rows=5000 matches=\(result.matches.count) ms=\(ms)")
        #expect(result.matches.count == 10)
        #expect(ms < 250, "searching 5,000 rows took \(ms) ms")
    }

    @Test func crossTranscriptSearchReadsCacheAndDeltasResolvesTerminalIDAndWritesNoExtraFiles() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "heeler-search-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let host = Host(id: hostID, address: "192.0.2.10", username: "dev")
        let cache = FileChatTranscriptCache(root: root, knownHosts: InMemoryKnownHostsStore())

        let convA = "00000000-0000-4000-8000-0000000000aa"
        let convB = "00000000-0000-4000-8000-0000000000bb"
        let keyA = ChatCacheKey(hostID: hostID, herdrSession: "", program: .claude, conversationID: convA)
        let keyB = ChatCacheKey(hostID: hostID, herdrSession: "", program: .codex, conversationID: convB)

        let baseEntriesA = [
            makeEntry("a1", offset: 10, .user(ChatUserMessage(text: "initial setup"))),
            makeEntry("a2", offset: 80, .assistant(ChatAssistantMessage(text: "deployed successfully"))),
        ]
        let docA = ChatCacheDocument(
            key: keyA, adapterRevision: 1, transcriptPath: "/var/empty/a.jsonl", head: Data("a".utf8),
            coverageStart: 0, coverageEnd: 100, reachedStart: true, title: "Alpha Deploy",
            entries: baseEntriesA, savedAt: Date(timeIntervalSince1970: 1_700_000_000))
        await cache.save(docA)

        // Append a delta sidecar update carrying the search hit only in the delta.
        var deltaDocA = docA
        deltaDocA.entries.append(
            makeEntry("a3", offset: 240, .assistant(ChatAssistantMessage(text: "fixed QuasarChecksum bug"))))
        deltaDocA.coverageEnd = 300
        deltaDocA.savedAt = Date(timeIntervalSince1970: 1_700_000_100)
        await cache.save(deltaDocA)

        let docB = ChatCacheDocument(
            key: keyB, adapterRevision: 1, transcriptPath: "/var/empty/b.jsonl", head: Data("b".utf8),
            coverageStart: 0, coverageEnd: 200, reachedStart: true, title: "Unrelated Room",
            entries: [makeEntry("b1", offset: 42, .user(ChatUserMessage(text: "nothing matching here")))],
            savedAt: Date(timeIntervalSince1970: 1_700_000_050))
        await cache.save(docB)

        let savedAgent = ChatCachedAgent(
            ConsoleAgent(
                hostID: hostID, hostName: "Builder",
                agent: Agent(
                    terminalID: "term-alpha-99", kind: ChatProgram.claude.rawValue, title: "Alpha",
                    status: .idle, workspaceID: "w1", tabID: "t1", paneID: "p1", cwd: "/var/empty",
                    revision: 1,
                    agentSession: AgentSessionInfo(
                        agent: ChatProgram.claude.sessionNaming.agent,
                        kind: .id,
                        source: ChatProgram.claude.sessionNaming.source,
                        value: convA)),
                workspaceLabel: nil, repositoryCheckout: nil, backend: host.serverKind.agentBackend,
                hostUsername: "dev", tabLabel: nil, tabPosition: nil, workspaceTabCount: 1,
                snapshotOrder: 0, paneLabel: nil))
        await cache.saveAgentDirectory(.init(agents: [savedAgent]), for: host)

        let filesBefore = try Self.relativeFiles(under: root)
        let service = CrossTranscriptSearchService(cacheRoot: root)
        let found = await service.search(query: "quasarchecksum", hostNames: [hostID: "Builder"])
        let filesAfter = try Self.relativeFiles(under: root)

        #expect(filesAfter == filesBefore, "G2: cross-transcript search must not write any extra files on disk")
        #expect(found.scannedFiles == 2)
        #expect(found.prefilteredOutFiles == 1, "unrelated JSON file should skip JSONDecoder")
        #expect(found.hits.count == 1)
        let hit = try #require(found.hits.first)
        #expect(hit.hostID == hostID)
        #expect(hit.hostName == "Builder")
        #expect(hit.terminalID == "term-alpha-99")
        #expect(hit.entryOffset == 240)
        #expect(hit.jumpTarget == (hostID, "term-alpha-99", 240))
    }

    @Test func crossTranscriptSearchRespectsLockedDeviceAndSkipsCorruptFiles() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "heeler-search-lock-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let hostDir = root.appending(path: "v1/\(hostID.uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: hostDir, withIntermediateDirectories: true)
        let corruptURL = hostDir.appending(path: "deadbeef.json")
        try Data("not json containing secretneedle".utf8).write(to: corruptURL)

        let lockedService = CrossTranscriptSearchService(cacheRoot: root, protectedDataAvailable: { false })
        let locked = await lockedService.search(query: "secretneedle")
        #expect(locked.hits.isEmpty)
        #expect(locked.scannedFiles == 0)

        let openService = CrossTranscriptSearchService(cacheRoot: root, protectedDataAvailable: { true })
        let open = await openService.search(query: "secretneedle")
        #expect(open.hits.isEmpty)
        #expect(open.skippedFiles == 1)
        #expect(FileManager.default.fileExists(atPath: corruptURL.path), "read-only search must never delete files")
    }

    @Test func crossTranscriptPrefilterHandlesEscapedSlashesSafely() {
        let jsonData = Data(#"{"text":"path \/var\/empty\/file.swift"}"#.utf8)
        #expect(ChatFindEngine.mayContainASCII(query: "/var/empty", in: jsonData))
        #expect(!ChatFindEngine.mayContainASCII(query: "definitelymissing", in: jsonData))

        // Diacritics (non-ASCII UTF-8 and \uXXXX escapes) must never be rejected by ASCII prefilter.
        let cafeUTF8 = Data(#"{"text":"café"}"#.utf8)
        #expect(ChatFindEngine.mayContainASCII(query: "CAFE", in: cafeUTF8))
        let cafeEscaped = Data(#"{"text":"caf\u00e9"}"#.utf8)
        #expect(ChatFindEngine.mayContainASCII(query: "CAFE", in: cafeEscaped))
    }

    @Test func crossTranscriptSearchMatchesDiacriticsInBaseAndDeltaAndReturnsNewestHits() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "heeler-search-diacritic-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let cache = FileChatTranscriptCache(root: root, knownHosts: InMemoryKnownHostsStore())
        let key = ChatCacheKey(hostID: hostID, herdrSession: "", program: .claude, conversationID: "00000000-0000-4000-8000-0000000000dd")
        let baseEntries = [
            makeEntry("d1", offset: 10, .user(ChatUserMessage(text: "visiting the café today"))),
            makeEntry("d2", offset: 20, .user(ChatUserMessage(text: "RepeatHit 20"))),
            makeEntry("d3", offset: 30, .user(ChatUserMessage(text: "RepeatHit 30"))),
            makeEntry("d4", offset: 40, .user(ChatUserMessage(text: "RepeatHit 40"))),
            makeEntry("d5", offset: 50, .user(ChatUserMessage(text: "RepeatHit 50"))),
            makeEntry("d6", offset: 60, .user(ChatUserMessage(text: "RepeatHit 60"))),
        ]
        var doc = ChatCacheDocument(
            key: key, adapterRevision: 1, transcriptPath: "/var/empty/d.jsonl", head: Data("d".utf8),
            coverageStart: 0, coverageEnd: 100, reachedStart: true, title: "Diacritic Room",
            entries: baseEntries, savedAt: Date(timeIntervalSince1970: 1_700_000_000))
        await cache.save(doc)

        doc.entries.append(makeEntry("d7", offset: 70, .assistant(ChatAssistantMessage(text: "updated résumé"))))
        doc.entries.append(makeEntry("d8", offset: 80, .assistant(ChatAssistantMessage(text: "RepeatHit 80"))))
        doc.entries.append(makeEntry("d9", offset: 90, .assistant(ChatAssistantMessage(text: "RepeatHit 90"))))
        doc.coverageEnd = 200
        doc.savedAt = Date(timeIntervalSince1970: 1_700_000_100)
        await cache.save(doc)

        let service = CrossTranscriptSearchService(cacheRoot: root)

        let cafe = await service.search(query: "CAFE")
        #expect(cafe.hits.count == 1)
        #expect(cafe.hits.first?.entryOffset == 10)

        let resume = await service.search(query: "RESUME")
        #expect(resume.hits.count == 1)
        #expect(resume.hits.first?.entryOffset == 70)

        let newest = await service.search(query: "RepeatHit", maxHitsPerConversation: 5)
        #expect(newest.isTruncated, "7 matching entries capped at 5 must report isTruncated")
        #expect(newest.hits.map(\.entryOffset) == [90, 80, 60, 50, 40])
    }

    @Test func crossTranscriptSearchIgnoresStaleAndPartiallyMalformedSidecars() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "heeler-search-delta-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostID = UUID()
        let key = ChatCacheKey(hostID: hostID, herdrSession: "", program: .claude, conversationID: "00000000-0000-4000-8000-0000000000cc")
        let hostDir = root.appending(path: "v1/\(hostID.uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: hostDir, withIntermediateDirectories: true)

        let baseSavedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let baseDoc = ChatCacheDocument(
            key: key, adapterRevision: 1, transcriptPath: "/var/empty/c.jsonl", head: Data("c".utf8),
            coverageStart: 0, coverageEnd: 100, reachedStart: true, title: "BaseTitle",
            entries: [makeEntry("c1", offset: 10, .user(ChatUserMessage(text: "BaseMarkerOnly")))],
            savedAt: baseSavedAt)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let baseURL = hostDir.appending(path: "\(key.storageName).json")
        let sidecarURL = hostDir.appending(path: "\(key.storageName).delta.ndjson")
        try encoder.encode(baseDoc).write(to: baseURL)

        let service = CrossTranscriptSearchService(cacheRoot: root)

        // 1. Stale sidecar with matching key & entry count but wrong baseLastEntryID / coverageEnd.
        let staleLine: [String: Any] = [
            "formatVersion": ChatCacheDocument.currentFormatVersion,
            "key": try JSONSerialization.jsonObject(with: encoder.encode(key)),
            "baseEntryCount": 1,
            "baseLastEntryID": "wrong-id",
            "baseCoverageEnd": 999,
            "baseSavedAt": baseSavedAt.timeIntervalSince1970,
            "dropLastCount": 0,
            "appendedEntries": try JSONSerialization.jsonObject(with: encoder.encode([
                makeEntry("c2", offset: 110, .assistant(ChatAssistantMessage(text: "StaleDeltaNeedle")))
            ])),
            "coverageEnd": 200,
            "savedAt": baseSavedAt.addingTimeInterval(10).timeIntervalSince1970,
            "title": "StaleTitle",
        ]
        try (JSONSerialization.data(withJSONObject: staleLine) + Data("\n".utf8)).write(to: sidecarURL)
        let staleHit = await service.search(query: "StaleDeltaNeedle")
        #expect(staleHit.hits.isEmpty, "stale sidecar with mismatched baseLastEntryID/baseCoverageEnd must be ignored")
        let baseStillFound = await service.search(query: "BaseMarkerOnly")
        #expect(baseStillFound.hits.count == 1)

        // 2. Valid first line followed by malformed second line must discard ALL sidecar edits atomically.
        let validLine: [String: Any] = [
            "formatVersion": ChatCacheDocument.currentFormatVersion,
            "key": try JSONSerialization.jsonObject(with: encoder.encode(key)),
            "baseEntryCount": 1,
            "baseLastEntryID": "c1",
            "baseCoverageEnd": 100,
            "baseSavedAt": baseSavedAt.timeIntervalSince1970,
            "dropLastCount": 0,
            "appendedEntries": try JSONSerialization.jsonObject(with: encoder.encode([
                makeEntry("c2", offset: 110, .assistant(ChatAssistantMessage(text: "PartialLineOneNeedle")))
            ])),
            "coverageEnd": 200,
            "savedAt": baseSavedAt.addingTimeInterval(10).timeIntervalSince1970,
            "title": "UpdatedTitle",
        ]
        let combined = try JSONSerialization.data(withJSONObject: validLine) + Data("\n{not valid json\n".utf8)
        try combined.write(to: sidecarURL)
        let partialHit = await service.search(query: "PartialLineOneNeedle")
        #expect(partialHit.hits.isEmpty, "malformed later delta line must discard earlier sidecar lines")
        let unchangedBase = await service.search(query: "BaseMarkerOnly")
        #expect(unchangedBase.hits.count == 1)
    }

    @Test func crossTranscriptSearchHonorsTaskCancellation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "heeler-search-cancel-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostID = UUID()
        let cache = FileChatTranscriptCache(root: root, knownHosts: InMemoryKnownHostsStore())
        let key = ChatCacheKey(hostID: hostID, herdrSession: "", program: .claude, conversationID: "c1")
        await cache.save(ChatCacheDocument(
            key: key, adapterRevision: 1, transcriptPath: "/var/empty/c1.jsonl", head: Data("x".utf8),
            coverageStart: 0, coverageEnd: 10, reachedStart: true, title: "One",
            entries: [makeEntry("1", offset: 0, .user(ChatUserMessage(text: "needle")))],
            savedAt: Date()))

        let service = CrossTranscriptSearchService(cacheRoot: root)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.search(query: "needle")
        }
        let result = await task.value
        #expect(result.wasCancelled)
        #expect(result.hits.isEmpty)
    }

    @Test func inlineCodeFencesDoNotSwallowLinesOrFlipFollowingProseToCode() {
        let md = """
        ```inline needle```
        Before ```mid needle``` after
        Final prose needle.
        ```swift
        let block = "block needle"
        ```
        Trailing needle.
        """
        let entries = [makeEntry("e1", offset: 0, .assistant(ChatAssistantMessage(text: md)))]
        let result = ChatFindEngine.search(query: "needle", in: entries)
        #expect(result.matches.map(\.field) == [.code, .code, .message, .code, .message])
    }

    @Test func makeSnippetPreservesGraphemeClustersAndTableSearchDoesNotDoubleCount() throws {
        let text = String(repeating: "a", count: 40) + "👨‍👩‍👧‍👦🇺🇸" + " needle " + "🇺🇸👨‍👩‍👧‍👦" + String(repeating: "b", count: 40)
        let matchRange = try #require(text.range(of: "needle"))
        let (snippet, highlight) = ChatFindEngine.makeSnippet(in: text, matchRange: matchRange, radius: 3)
        #expect(!snippet.unicodeScalars.contains("\u{FFFD}"))
        #expect(snippet.contains("👨‍👩‍👧‍👦🇺🇸"))
        #expect(snippet.contains("🇺🇸👨‍👩‍👧‍👦"))
        #expect(highlight.upperBound <= snippet.utf16.count)

        let table = ChatMarkdownBlock.Table(
            columns: [.left, .left],
            rows: [
                [AttributedString("Header"), AttributedString("Value")],
                [AttributedString("TableNeedle"), AttributedString("42")],
            ])
        let block = ChatMarkdownBlock(
            kind: .table,
            content: AttributedString("Header | Value\nTableNeedle | 42"),
            text: "Header | Value\nTableNeedle | 42",
            table: table)
        let row = makeRow("t1", .assistant(source: "", blocks: [block]))
        let result = ChatFindEngine.search(query: "tableneedle", in: [row])
        #expect(result.matches.count == 1)
    }

    @Test func crossTranscriptSearchDifferentialOracleAndCrossHostDeltaOrderingAndSessionIDs() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "heeler-search-oracle-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let hostA = UUID()
        let hostB = UUID()
        let cache = FileChatTranscriptCache(root: root, knownHosts: InMemoryKnownHostsStore())
        let sharedConv = "00000000-0000-4000-8000-000000000099"

        let keyAClaude = ChatCacheKey(hostID: hostA, herdrSession: "core:s1:c1", program: .claude, conversationID: sharedConv)
        let keyACodex = ChatCacheKey(hostID: hostA, herdrSession: "core:s2:c2", program: .codex, conversationID: sharedConv)
        let keyB = ChatCacheKey(hostID: hostB, herdrSession: "", program: .claude, conversationID: "00000000-0000-4000-8000-000000000088")

        let docs: [ChatCacheDocument] = [
            ChatCacheDocument(
                key: keyAClaude, adapterRevision: 1, transcriptPath: "/var/empty/a1.jsonl", head: Data("1".utf8),
                coverageStart: 0, coverageEnd: 50, reachedStart: true, title: "Core One",
                entries: [makeEntry("1", offset: 10, .assistant(ChatAssistantMessage(text: "oracle café ```inline oracle```")))],
                savedAt: Date(timeIntervalSince1970: 1_700_000_010)),
            ChatCacheDocument(
                key: keyACodex, adapterRevision: 1, transcriptPath: "/var/empty/a2.jsonl", head: Data("2".utf8),
                coverageStart: 0, coverageEnd: 50, reachedStart: true, title: "Core Two",
                entries: [makeEntry("2", offset: 20, .assistant(ChatAssistantMessage(text: "oracle second session")))],
                savedAt: Date(timeIntervalSince1970: 1_700_000_020)),
            ChatCacheDocument(
                key: keyB, adapterRevision: 1, transcriptPath: "/var/empty/b.jsonl", head: Data("3".utf8),
                coverageStart: 0, coverageEnd: 50, reachedStart: true, title: "Host B",
                entries: [makeEntry("3", offset: 30, .user(ChatUserMessage(text: "base b")))],
                savedAt: Date(timeIntervalSince1970: 1_700_000_005)),
        ]
        for doc in docs { await cache.save(doc) }

        var docBUpdated = docs[2]
        docBUpdated.entries.append(makeEntry("4", offset: 40, .assistant(ChatAssistantMessage(text: "oracle delta newest"))))
        docBUpdated.coverageEnd = 100
        docBUpdated.savedAt = Date(timeIntervalSince1970: 1_700_000_500)
        await cache.save(docBUpdated)

        let fm = FileManager.default
        let hostADir = root.appending(path: "v1/\(hostA.uuidString.lowercased())", directoryHint: .isDirectory)
        let hostBDir = root.appending(path: "v1/\(hostB.uuidString.lowercased())", directoryHint: .isDirectory)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_100)], ofItemAtPath: hostADir.appending(path: "\(keyAClaude.storageName).json").path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_100)], ofItemAtPath: hostADir.appending(path: "\(keyACodex.storageName).json").path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_005)], ofItemAtPath: hostBDir.appending(path: "\(keyB.storageName).json").path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_900)], ofItemAtPath: hostBDir.appending(path: "\(keyB.storageName).delta.ndjson").path)

        let hostObjA = Host(id: hostA, address: "192.0.2.11", username: "dev")
        let agent1 = ChatCachedAgent(
            ConsoleAgent(
                hostID: hostA, hostName: "A",
                agent: Agent(
                    terminalID: "term-c1", kind: ChatProgram.claude.rawValue, title: "C1",
                    status: .idle, workspaceID: "w1", tabID: "t1", paneID: "p1", cwd: "/var/empty", revision: 1,
                    agentSession: AgentSessionInfo(
                        agent: ChatProgram.claude.sessionNaming.agent, kind: .id,
                        source: ChatProgram.claude.sessionNaming.source, value: sharedConv)),
                workspaceLabel: nil, repositoryCheckout: nil, backend: hostObjA.serverKind.agentBackend,
                hostUsername: "dev", tabLabel: nil, tabPosition: nil, workspaceTabCount: 1,
                snapshotOrder: 0, paneLabel: nil),
            coreScope: "core:s1:c1")
        let agent2 = ChatCachedAgent(
            ConsoleAgent(
                hostID: hostA, hostName: "A",
                agent: Agent(
                    terminalID: "term-c2", kind: ChatProgram.codex.rawValue, title: "C2",
                    status: .idle, workspaceID: "w2", tabID: "t2", paneID: "p2", cwd: "/var/empty", revision: 1,
                    agentSession: AgentSessionInfo(
                        agent: ChatProgram.codex.sessionNaming.agent, kind: .id,
                        source: ChatProgram.codex.sessionNaming.source, value: sharedConv)),
                workspaceLabel: nil, repositoryCheckout: nil, backend: hostObjA.serverKind.agentBackend,
                hostUsername: "dev", tabLabel: nil, tabPosition: nil, workspaceTabCount: 1,
                snapshotOrder: 1, paneLabel: nil),
            coreScope: "core:s2:c2")
        await cache.saveAgentDirectory(.init(agents: [agent1, agent2]), for: hostObjA)

        let service = CrossTranscriptSearchService(cacheRoot: root, protectedDataAvailable: { true })
        let full = await service.search(query: "oracle")
        #expect(Set(full.hits.map(\.id)).count == full.hits.count, "hit IDs must be unique across sessions/programs")
        #expect(full.hits.first { $0.herdrSession == "core:s1:c1" }?.terminalID == "term-c1")
        #expect(full.hits.first { $0.herdrSession == "core:s2:c2" }?.terminalID == "term-c2")
        #expect(full.hits.first?.hostID == hostB, "newer delta mtime on host B must sort first across hosts")

        // Differential oracle: CrossTranscriptSearchService hits must match naive ChatFindEngine.search per doc.
        let expectedDocs = [docs[0], docs[1], docBUpdated]
        var oracleTriples: Set<String> = []
        for doc in expectedDocs {
            let found = ChatFindEngine.search(query: "oracle", in: Array(doc.entries.reversed()), maxMatches: 5)
            for match in found.matches {
                oracleTriples.insert("\(doc.key.hostID.uuidString):\(doc.key.herdrSession):\(doc.key.program.rawValue):\(match.entryID?.rawValue ?? ""):\(match.matchIndex)")
            }
        }
        let actualTriples = Set(full.hits.map { "\($0.hostID.uuidString):\($0.herdrSession):\($0.program.rawValue):\($0.entryID.rawValue):\($0.id.split(separator: ":").last ?? "")" })
        #expect(actualTriples == oracleTriples)
    }

    private static func relativeFiles(under root: URL) throws -> Set<String> {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        var items: Set<String> = []
        for case let url as URL in enumerator {
            items.insert(url.path.replacingOccurrences(of: root.path, with: ""))
        }
        return items
    }
}
