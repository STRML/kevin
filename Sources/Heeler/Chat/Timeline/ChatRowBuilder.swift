import CoreGraphics
import Foundation

/// What the timeline is built from.
struct ChatTimelineInput: Equatable, Sendable {
    var entries: [ChatEntry]
    var pending: [ChatPendingEcho]
    var older: ChatOlderHistory
    /// Optional digest identifying `entries` (transcript revision + overlay
    /// state) so `@MainActor` `updateIfNeeded` skips O(N) entry comparisons
    /// when only signals or pending echoes changed.
    var entriesRevision: Int?

    init(
        entries: [ChatEntry] = [], pending: [ChatPendingEcho] = [], older: ChatOlderHistory = .reachedStart,
        entriesRevision: Int? = nil
    ) {
        self.entries = entries
        self.pending = pending
        self.older = older
        self.entriesRevision = entriesRevision
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.older == rhs.older, lhs.pending == rhs.pending, lhs.entries.count == rhs.entries.count else {
            return false
        }
        if let lRev = lhs.entriesRevision, let rRev = rhs.entriesRevision, lRev == rRev,
            lhs.entries.first?.id == rhs.entries.first?.id,
            lhs.entries.last?.id == rhs.entries.last?.id
        {
            return true
        }
        if lhs.entries.last != rhs.entries.last {
            return false
        }
        return lhs.entries == rhs.entries
    }
}

/// Turns entries into timeline rows off the main actor.
///
/// Parsing Markdown is the expensive part, so each row keeps what it was
/// built from: an unchanged entry keeps its row, revision and blocks, and an
/// entry whose text did not change keeps its blocks. Revisions come from one
/// counter, so a row that leaves and comes back can never match a height
/// measured for its earlier content.
actor ChatRowBuilder {
    private enum Source: Equatable {
        case entry(ChatEntry.Content)
        case pending(ChatPendingEcho)
        case older(ChatOlderHistory)
    }

    private struct Memo {
        var source: Source
        var entry: ChatEntry?
        var topSpacing: CGFloat
        var revision: Int
        var blocks: [ChatMarkdownBlock]
        var markdownIncremental: ChatMarkdown.IncrementalState?
        var row: ChatRow
    }

    private var entryMemos: [ChatRowID: Memo] = [:]
    private var pendingMemos: [ChatRowID: Memo] = [:]
    private var olderMemo: Memo?
    private var cachedEntriesRevision: Int?
    private var cachedEntryCount = 0
    private var cachedHasOlderRow = false
    private var cachedEntries: [ChatEntry] = []
    private var cachedEntryRows: [ChatRow] = []
    private var lastRevision = 0

    func rows(for input: ChatTimelineInput) async -> [ChatRow] {
        let hasOlderRow = input.older != .reachedStart

        // Zero-copy fast path when there is no Load Earlier row and no pending
        // echoes (the 99% steady-state streaming case): return `cachedEntryRows`
        // directly instead of copying all N rows a second time.
        if !hasOlderRow && input.pending.isEmpty {
            olderMemo = nil
            if !pendingMemos.isEmpty { pendingMemos.removeAll(keepingCapacity: true) }
            if let revision = input.entriesRevision,
                revision == cachedEntriesRevision,
                input.entries.count == cachedEntryCount,
                !cachedHasOlderRow
            {
                return cachedEntryRows
            }
            if !cachedHasOlderRow,
                !cachedEntries.isEmpty,
                input.entries.count >= cachedEntries.count,
                cachedEntries.count == cachedEntryRows.count,
                let fastRows = tryTailFastPath(
                    entries: input.entries,
                    olderContent: nil,
                    revision: input.entriesRevision)
            {
                return fastRows
            }
        }

        var rows: [ChatRow] = []
        rows.reserveCapacity(input.entries.count + input.pending.count + (hasOlderRow ? 1 : 0))

        if hasOlderRow {
            let source = Source.older(input.older)
            let spacing = Self.spacing(before: source, after: nil)
            let memo = buildMemo(id: .olderHistory, source: source, spacing: spacing, existing: olderMemo)
            olderMemo = memo
            rows.append(memo.row)
        } else {
            olderMemo = nil
        }

        if let revision = input.entriesRevision,
            revision == cachedEntriesRevision,
            input.entries.count == cachedEntryCount,
            hasOlderRow == cachedHasOlderRow
        {
            rows.append(contentsOf: cachedEntryRows)
        } else if hasOlderRow == cachedHasOlderRow,
            !cachedEntries.isEmpty,
            input.entries.count >= cachedEntries.count,
            cachedEntries.count == cachedEntryRows.count,
            let fastRows = tryTailFastPath(
                entries: input.entries,
                olderContent: rows.last?.content,
                revision: input.entriesRevision)
        {
            rows.append(contentsOf: fastRows)
        } else {
            var entryRows: [ChatRow] = []
            entryRows.reserveCapacity(input.entries.count)
            var seenEntryIDs = Set<ChatRowID>(minimumCapacity: input.entries.count)
            var previousContent = rows.last?.content
            let parsed = await parseMissingMarkdown(in: input.entries)

            for entry in input.entries {
                let id = ChatRowID.entry(entry.id)
                guard seenEntryIDs.insert(id).inserted else {
                    assertionFailure("duplicate Chat row \(id)")
                    continue
                }
                let source = Source.entry(entry.content)
                let spacing = Self.spacing(before: source, after: previousContent)
                let existing = entryMemos[id]
                let memo: Memo
                if let existing, existing.topSpacing == spacing,
                    existing.entry.map({ $0.hasSameStorage(as: entry) }) == true || existing.source == source
                {
                    memo = existing
                } else {
                    memo = buildMemo(
                        id: id, source: source, entry: entry, spacing: spacing, existing: existing,
                        parsed: parsed[entry.id])
                    entryMemos[id] = memo
                }
                entryRows.append(memo.row)
                previousContent = memo.row.content
            }

            if entryMemos.count > seenEntryIDs.count {
                entryMemos = entryMemos.filter { seenEntryIDs.contains($0.key) }
            }
            cachedEntriesRevision = input.entriesRevision
            cachedEntryCount = input.entries.count
            cachedHasOlderRow = hasOlderRow
            cachedEntries = input.entries
            cachedEntryRows = entryRows
            rows.append(contentsOf: entryRows)
        }

        if input.pending.isEmpty {
            if !pendingMemos.isEmpty { pendingMemos.removeAll(keepingCapacity: true) }
        } else {
            var seenPendingIDs = Set<ChatRowID>(minimumCapacity: input.pending.count)
            for echo in input.pending {
                let id = ChatRowID.pending(echo.id)
                guard seenPendingIDs.insert(id).inserted else {
                    assertionFailure("duplicate Chat row \(id)")
                    continue
                }
                let source = Source.pending(echo)
                let spacing = Self.spacing(before: source, after: rows.last?.content)
                let existing = pendingMemos[id]
                let memo: Memo
                if let existing, existing.topSpacing == spacing, existing.source == source {
                    memo = existing
                } else {
                    memo = buildMemo(id: id, source: source, spacing: spacing, existing: existing)
                    pendingMemos[id] = memo
                }
                rows.append(memo.row)
            }
            if pendingMemos.count > seenPendingIDs.count {
                pendingMemos = pendingMemos.filter { seenPendingIDs.contains($0.key) }
            }
        }

        return rows
    }

    /// Fast path for streaming tail edits and small tail appends: avoids full
    /// `Set`/`Dictionary` rebuilds and `parseMissingMarkdown` passes when the
    /// settled prefix of `cachedEntries` is unchanged.
    private func tryTailFastPath(
        entries: [ChatEntry],
        olderContent: ChatRow.Content?,
        revision: Int?
    ) -> [ChatRow]? {
        let oldCount = cachedEntries.count
        var diffStart = 0
        while diffStart < oldCount {
            let entry = entries[diffStart]
            let cached = cachedEntries[diffStart]
            if entry.hasSameStorage(as: cached) {
                diffStart += 1
                continue
            }
            if entry.id != cached.id || entry.content != cached.content {
                break
            }
            diffStart += 1
        }
        let changedTailCount = entries.count - diffStart
        guard changedTailCount < Self.parallelParseThreshold else { return nil }
        // Require any overwritten positions to keep the same IDs so `entryMemos`
        // cannot accumulate orphaned entries or miss duplicates.
        for index in diffStart..<oldCount {
            if entries[index].id != cachedEntries[index].id {
                return nil
            }
        }
        // Reject duplicate newly appended IDs by falling back to the full path.
        if entries.count > oldCount {
            var appendedIDs: Set<ChatRowID> = []
            for index in oldCount..<entries.count {
                let id = ChatRowID.entry(entries[index].id)
                if entryMemos[id] != nil || !appendedIDs.insert(id).inserted {
                    return nil
                }
            }
        }
        if diffStart == entries.count {
            cachedEntriesRevision = revision
            return cachedEntryRows
        }

        var entryRows = cachedEntryRows
        var previousContent: ChatRow.Content? = diffStart > 0 ? entryRows[diffStart - 1].content : olderContent
        for index in diffStart..<entries.count {
            let entry = entries[index]
            let id = ChatRowID.entry(entry.id)
            let source = Source.entry(entry.content)
            let spacing = Self.spacing(before: source, after: previousContent)
            let existing = entryMemos[id]
            let memo: Memo
            if let existing, existing.topSpacing == spacing,
                existing.entry.map({ $0.hasSameStorage(as: entry) }) == true || existing.source == source
            {
                memo = existing
            } else {
                memo = buildMemo(id: id, source: source, entry: entry, spacing: spacing, existing: existing, parsed: nil)
                entryMemos[id] = memo
            }
            if index < entryRows.count {
                entryRows[index] = memo.row
            } else {
                entryRows.append(memo.row)
            }
            previousContent = memo.row.content
        }
        cachedEntriesRevision = revision
        cachedEntryCount = entries.count
        cachedEntries = entries
        cachedEntryRows = entryRows
        return entryRows
    }

    func reset() {
        entryMemos = [:]
        pendingMemos = [:]
        olderMemo = nil
        cachedEntriesRevision = nil
        cachedEntryCount = 0
        cachedHasOlderRow = false
        cachedEntries = []
        cachedEntryRows = []
    }

    /// Entries with no memo at all, parsed across a bounded Swift concurrency
    /// task group so the actor yields instead of blocking cooperative threads.
    private func parseMissingMarkdown(in entries: [ChatEntry]) async -> [ChatEntryID: [ChatMarkdownBlock]] {
        var missing: [(id: ChatEntryID, text: String)] = []
        var seen = Set<ChatEntryID>(minimumCapacity: entries.count)
        for entry in entries {
            guard seen.insert(entry.id).inserted else { continue }
            guard let text = Self.markdownSource(of: .entry(entry.content)) else { continue }
            if entryMemos[.entry(entry.id)] != nil { continue }
            missing.append((id: entry.id, text: text))
        }
        guard missing.count >= Self.parallelParseThreshold else { return [:] }
        return await Self.parseInParallel(missing)
    }

    private nonisolated static func parseInParallel(
        _ missing: [(id: ChatEntryID, text: String)]
    ) async -> [ChatEntryID: [ChatMarkdownBlock]] {
        let maxConcurrency = max(1, ProcessInfo.processInfo.activeProcessorCount)
        return await withTaskGroup(
            of: (ChatEntryID, [ChatMarkdownBlock]).self,
            returning: [ChatEntryID: [ChatMarkdownBlock]].self
        ) { group in
            var nextIndex = 0
            let initialCount = min(maxConcurrency, missing.count)
            while nextIndex < initialCount {
                let item = missing[nextIndex]
                nextIndex += 1
                group.addTask {
                    let blocks = autoreleasepool {
                        ChatMarkdown.blocks(from: item.text)
                    }
                    return (item.id, blocks)
                }
            }

            var parsed: [ChatEntryID: [ChatMarkdownBlock]] = [:]
            parsed.reserveCapacity(missing.count)
            for await (id, blocks) in group {
                parsed[id] = blocks
                if nextIndex < missing.count {
                    let item = missing[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let blocks = autoreleasepool {
                            ChatMarkdown.blocks(from: item.text)
                        }
                        return (item.id, blocks)
                    }
                }
            }
            return parsed
        }
    }

    private static let parallelParseThreshold = 8

    private func buildMemo(
        id: ChatRowID, source: Source, entry: ChatEntry? = nil, spacing: CGFloat, existing: Memo?,
        parsed: [ChatMarkdownBlock]? = nil
    ) -> Memo {
        if let existing, existing.topSpacing == spacing, existing.source == source {
            return existing
        }
        lastRevision += 1
        let (blocks, markdownIncremental) = Self.blocks(for: source, reusing: existing, parsed: parsed)
        let builtContent = Self.content(for: source, blocks: blocks)
        let markedText: AttributedString?
        let messageImages: [ChatImageLink.Reference]
        let inlineDiffs: [String: ChatFileDiff]
        let minimumLines: Int?
        let userDisplayedBytes: Int?
        if let existing, existing.source == source {
            markedText = existing.row.precomputedMarkedText
            messageImages = existing.row.precomputedMessageImages ?? []
            inlineDiffs = existing.row.precomputedInlineDiffs
            minimumLines = existing.row.precomputedMinimumLines
            userDisplayedBytes = existing.row.precomputedUserDisplayedBytes
        } else {
            markedText = ChatRow.computeMarkedText(for: builtContent)
            messageImages = ChatRow.computeMessageImages(for: builtContent, markedText: markedText)
            inlineDiffs = ChatRow.computeInlineDiffs(for: builtContent)
            minimumLines = ChatRow.computeMinimumLines(for: builtContent)
            userDisplayedBytes = ChatRow.computeUserDisplayedBytes(for: builtContent, markedText: markedText)
        }
        let builtRow = ChatRow(
            id: id,
            content: builtContent,
            revision: lastRevision,
            topSpacing: spacing,
            precomputedMarkedText: markedText,
            precomputedMessageImages: messageImages,
            precomputedInlineDiffs: inlineDiffs,
            precomputedMinimumLines: minimumLines,
            precomputedUserDisplayedBytes: userDisplayedBytes)
        return Memo(
            source: source, entry: entry, topSpacing: spacing, revision: lastRevision,
            blocks: blocks, markdownIncremental: markdownIncremental, row: builtRow)
    }

    private static func spacing(before source: Source, after previous: ChatRow.Content?) -> CGFloat {
        guard let previous else { return 8 }
        switch source {
        case .entry(.user), .pending:
            return 24
        case .entry(.notice(let notice)) where notice.userCommandText != nil:
            return 24
        case .entry(.tool), .entry(.reasoning):
            switch previous {
            case .tool, .reasoning, .toolGroup: return 4
            default: return 10
            }
        case .entry(.divider):
            return 20
        case .older:
            return 0
        case .entry(.assistant), .entry(.plan), .entry(.questions), .entry(.notice):
            return 12
        }
    }

    private static func markdownSource(of source: Source) -> String? {
        switch source {
        case .entry(.assistant(let message)): message.text
        case .entry(.plan(let plan)): plan.text
        default: nil
        }
    }

    private static func blocks(
        for source: Source, reusing old: Memo?, parsed: [ChatMarkdownBlock]?
    ) -> ([ChatMarkdownBlock], ChatMarkdown.IncrementalState?) {
        guard let text = markdownSource(of: source) else { return ([], nil) }
        if let old, markdownSource(of: old.source) == text {
            return (old.blocks, old.markdownIncremental)
        }
        if let parsed {
            return (parsed, nil)
        }
        return ChatMarkdown.blocksIncremental(from: text, previousState: old?.markdownIncremental)
    }

    private static func content(for source: Source, blocks: [ChatMarkdownBlock]) -> ChatRow.Content {
        switch source {
        case .entry(let content):
            switch content {
            case .user(let message): .user(message)
            case .assistant(let message): .assistant(source: message.text, blocks: blocks)
            case .reasoning(let reasoning): .reasoning(reasoning)
            case .tool(let tool): .tool(tool)
            case .plan(let plan): .plan(plan, blocks: blocks)
            case .questions(let set): .questions(set.questions)
            case .notice(let notice): .notice(notice)
            case .divider(let divider): .divider(divider)
            }
        case .pending(let echo): .pending(echo)
        case .older(let older): .olderHistory(older)
        }
    }

    /// A user's message starts a turn and gets the most room; the steps of
    /// one turn (reasoning, tools) sit close together.
    static func spacing(before content: ChatRow.Content, after previous: ChatRow.Content?) -> CGFloat {
        guard let previous else { return 8 }
        switch content {
        case .user, .pending:
            return 24
        case .notice(let notice) where notice.userCommandText != nil:
            return 24
        case .tool, .reasoning, .toolGroup:
            switch previous {
            case .tool, .reasoning, .toolGroup: return 4
            default: return 10
            }
        case .turnHeader:
            return 10
        case .divider:
            return 20
        case .olderHistory:
            return 0
        case .assistant, .plan, .questions, .notice:
            return 12
        }
    }
}
