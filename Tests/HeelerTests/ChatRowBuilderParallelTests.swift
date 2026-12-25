import Foundation
import Testing

@testable import Heeler

/// Rows built with the Markdown parsed on every core must equal rows built one entry at a time: the same blocks
/// from the same text, in the same order, with every unchanged entry keeping its row.
@Suite("Chat rows built in parallel")
struct ChatRowBuilderParallelTests {
    private static func entry(_ index: Int, text: String? = nil) -> ChatEntry {
        let content: ChatEntry.Content
        switch index % 5 {
        case 0:
            content = .user(ChatUserMessage(text: "Question \(index)"))
        case 1:
            content = .assistant(ChatAssistantMessage(text: ""))
        default:
            content = .assistant(
                ChatAssistantMessage(text: text ?? SwarmPerfFixture.body(bytes: 600 + index * 7, seed: index, citing: nil)))
        }
        return ChatEntry(id: ChatEntryID("e\(index)"), sourceOffset: UInt64(index) * 100, content: content)
    }

    private static func assistantBlocks(_ rows: [ChatRow]) -> [(id: ChatRowID, source: String, blocks: [ChatMarkdownBlock])] {
        rows.compactMap { row in
            guard case .assistant(let source, let blocks) = row.content else { return nil }
            return (row.id, source, blocks)
        }
    }

    @Test func parallelParsingGivesTheBlocksThePlainParserGivesAndKeepsUnchangedRows() async {
        var entries = (0..<120).map { Self.entry($0) }
        let builder = ChatRowBuilder()
        let first = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 1))
        #expect(first.count == entries.count)
        for built in Self.assistantBlocks(first) {
            #expect(built.blocks == ChatMarkdown.blocks(from: built.source), "\(built.id)")
        }

        var edited = Set<ChatEntryID>()
        for index in stride(from: 2, to: 120, by: 7) where index % 5 >= 2 {
            entries[index] = Self.entry(index, text: "# Edited \(index)\n\n- one\n- two\n\n```\ncode\n```")
            edited.insert(entries[index].id)
        }
        #expect(edited.count >= 8, "the edited pass changes only \(edited.count) rows")
        let second = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 2))
        #expect(second.map(\.id) == first.map(\.id))
        for built in Self.assistantBlocks(second) {
            #expect(built.blocks == ChatMarkdown.blocks(from: built.source), "\(built.id)")
        }
        let firstByID = Dictionary(uniqueKeysWithValues: first.map { ($0.id, $0.revision) })
        for (entry, row) in zip(entries, second) {
            if edited.contains(entry.id) {
                #expect(row.revision != firstByID[row.id], "an edited row keeps its revision: \(row.id)")
            } else {
                #expect(row.revision == firstByID[row.id], "an unchanged row changed revision: \(row.id)")
            }
        }
    }

    @Test func newEntriesParsedTogetherLeaveEveryEarlierRowAsItWas() async {
        var entries = (0..<60).map { Self.entry($0) }
        let builder = ChatRowBuilder()
        let first = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 1))
        entries += (60..<90).map { Self.entry($0) }
        let second = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 2))
        #expect(second.count == 90)
        for built in Self.assistantBlocks(second) {
            #expect(built.blocks == ChatMarkdown.blocks(from: built.source), "\(built.id)")
        }
        let firstByID = Dictionary(uniqueKeysWithValues: first.map { ($0.id, $0.revision) })
        for row in second.prefix(60) {
            #expect(row.revision == firstByID[row.id], "an earlier row changed revision: \(row.id)")
        }
    }

    @Test func fewEntriesAreParsedOneAtATimeToTheSameBlocks() async {
        let entries = (0..<6).map { Self.entry($0) }
        let rows = await ChatRowBuilder().rows(for: ChatTimelineInput(entries: entries, entriesRevision: 1))
        for built in Self.assistantBlocks(rows) {
            #expect(built.blocks == ChatMarkdown.blocks(from: built.source))
        }
    }

    @Test func concurrentBuildersYieldCooperativelyAndProduceExactBlocks() async {
        let entriesA = (0..<48).map { Self.entry($0) }
        let entriesB = (48..<96).map { Self.entry($0) }
        let builderA = ChatRowBuilder()
        let builderB = ChatRowBuilder()
        async let rowsA = builderA.rows(for: ChatTimelineInput(entries: entriesA, entriesRevision: 1))
        async let rowsB = builderB.rows(for: ChatTimelineInput(entries: entriesB, entriesRevision: 1))
        let (builtA, builtB) = await (rowsA, rowsB)
        #expect(builtA.count == entriesA.count)
        #expect(builtB.count == entriesB.count)
        for built in Self.assistantBlocks(builtA) + Self.assistantBlocks(builtB) {
            #expect(built.blocks == ChatMarkdown.blocks(from: built.source), "\(built.id)")
        }
    }
}
