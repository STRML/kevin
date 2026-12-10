import SwiftUI
import UIKit

// MARK: - Off-Main-Actor Markdown Parser

/// Parses Swarm Markdown blocks off the main actor so scrolling and 1-second live
/// Swarm polls never run `ChatMarkdown.blocks(from:)` on the UI thread. The models
/// that ask keep the results, so the parser holds none.
actor ChatSwarmMarkdownParser {
    struct Entry: Sendable {
        let key: String
        let source: String
        let blocks: [ChatMarkdownBlock]
    }

    func parseBatch(
        _ items: [(key: String, source: String)],
        onChunk: @MainActor @Sendable ([Entry]) -> Void
    ) async {
        guard !items.isEmpty else { return }
        var chunk: [Entry] = []
        chunk.reserveCapacity(min(items.count, 8))
        var firstChunkSize = 6

        for (key, source) in items {
            if Task.isCancelled { return }
            chunk.append(Entry(key: key, source: source, blocks: ChatMarkdown.blocks(from: source)))
            if chunk.count >= firstChunkSize {
                let ready = chunk
                chunk.removeAll(keepingCapacity: true)
                firstChunkSize = 24
                await onChunk(ready)
            }
        }
        if !chunk.isEmpty, !Task.isCancelled {
            await onChunk(chunk)
        }
    }
}

// MARK: - Board Filter, Row & Model

enum ChatSwarmBoardFilter: Equatable, Hashable, Sendable {
    case all
    case done
    case stall
    case channel(String)
    case author(String)

    func matches(_ message: AgySwarmSnapshot.BoardMessage) -> Bool {
        switch self {
        case .all:
            return true
        case .done:
            return message.isMarkedDone
        case .stall:
            return message.isMarkedStall
        case .channel(let name):
            return message.channel == name
        case .author(let name):
            return message.agent.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    var scopeKey: String {
        switch self {
        case .all: "*"
        case .done: "done"
        case .stall: "stall"
        case .channel(let name): "ch:\(name)"
        case .author(let name): "au:\(name.lowercased())"
        }
    }

    struct Option: Identifiable, Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case neutral
            case done
            case stall
            case archivedChannel
        }

        let filter: ChatSwarmBoardFilter
        let label: String
        let count: Int?
        let kind: Kind

        var id: ChatSwarmBoardFilter { filter }
    }

    static func options(in swarm: AgySwarmSnapshot) -> [Option] {
        var result: [Option] = [
            Option(filter: .all, label: String(localized: "All"), count: nil, kind: .neutral),
        ]

        if !swarm.channels.isEmpty {
            result.append(
                Option(
                    filter: .channel(AgySwarmParser.mainChannel),
                    label: "#\(AgySwarmParser.mainChannel)",
                    count: nil,
                    kind: .neutral))
            for channel in swarm.channels {
                result.append(
                    Option(
                        filter: .channel(channel.name),
                        label: "#\(channel.name)",
                        count: nil,
                        kind: channel.isArchived ? .archivedChannel : .neutral))
            }
        }

        let doneCount = swarm.boardPosts.count { $0.isMarkedDone }
        if doneCount > 0 {
            result.append(
                Option(
                    filter: .done,
                    label: String(localized: "Done"),
                    count: doneCount,
                    kind: .done))
        }

        let stallCount = swarm.boardPosts.count { $0.isMarkedStall }
        if stallCount > 0 {
            result.append(
                Option(
                    filter: .stall,
                    label: String(localized: "Stall"),
                    count: stallCount,
                    kind: .stall))
        }

        var postAuthors: Set<String> = []
        var authorAppearance: [String] = []
        for post in swarm.boardPosts where !post.agent.isEmpty {
            let key = post.agent.lowercased()
            if postAuthors.insert(key).inserted {
                authorAppearance.append(post.agent)
            }
        }
        if authorAppearance.count >= 2 {
            var added: Set<String> = []
            var orderedAuthors: [String] = []
            for member in swarm.members {
                let key = member.name.lowercased()
                if postAuthors.contains(key), added.insert(key).inserted {
                    orderedAuthors.append(member.name)
                }
            }
            for author in authorAppearance {
                let key = author.lowercased()
                if added.insert(key).inserted {
                    orderedAuthors.append(author)
                }
            }
            for author in orderedAuthors {
                result.append(
                    Option(
                        filter: .author(author),
                        label: "@\(author)",
                        count: nil,
                        kind: .neutral))
            }
        }

        return result.count > 1 ? result : []
    }
}

struct ChatSwarmBoardRow: Sendable, Equatable {
    let message: AgySwarmSnapshot.BoardMessage
    let citedSeqs: [Int]
    /// Whether this row truncates in the directory and advertises opening the
    /// dedicated Post Detail reader.
    let opensDetail: Bool
    let isHighlighted: Bool
    /// The feed's first post, which takes top rounded corners and no divider.
    let isFirst: Bool
    /// The feed's last post, which takes bottom rounded corners.
    let isLast: Bool

    var seq: Int { message.seq }

    /// Compact inset-grouped directory row: heading over either a short post's
    /// full text or a 2-line preview with trailing line-count badge.
    var extent: ChatRowExtent {
        let previewBytes =
            opensDetail
            ? min(message.singleLinePreview.utf8.count, 120)
            : min(message.text.utf8.count, 130)
        return ChatRowExtent(
            textBytes: previewBytes,
            blocks: 1,
            chrome: 44,
            inset: opensDetail ? 112 : 60)
    }
}

/// Keeps pre-parsed Markdown blocks, row revisions, and measured cell heights
/// for an Agent's Swarm Board across tab switches and sheet presentations.
#if DEBUG
/// Counts scheduled work through completion, including a cancelled job still unwinding.
@MainActor
final class ChatSwarmSheetActivity {
    var tasks = 0
    var delays = 0
    var parseJobsStarted = 0
}
#endif

@MainActor
@Observable
final class ChatSwarmBoardModel {
    #if DEBUG
    let sheetActivity = ChatSwarmSheetActivity()
    #endif

    private struct RowSource: Equatable {
        var message: AgySwarmSnapshot.BoardMessage
        var citedSeqs: [Int]
        var opensDetail: Bool
        var isHighlighted: Bool
        var isFirst: Bool
        var isLast: Bool
    }

    private struct RowMemo {
        var source: RowSource
        var revision: Int
    }

    private(set) var blocksRevision = 0

    @ObservationIgnored private let parser = ChatSwarmMarkdownParser()
    @ObservationIgnored private var trackedSwarmID: String?
    @ObservationIgnored private var warmedBoardRevision: Int?
    @ObservationIgnored private var blocksBySeq: [Int: (text: String, blocks: [ChatMarkdownBlock])] = [:]
    @ObservationIgnored private var inFlightSeqs: [Int: String] = [:]
    @ObservationIgnored private var parseTask: Task<Void, Never>?
    @ObservationIgnored private var rowMemos: [Int: RowMemo] = [:]
    @ObservationIgnored private var lastRowRevision = 0
    @ObservationIgnored private(set) var measuredHeights: [Int: ChatMeasuredHeight] = [:]
    @ObservationIgnored private var scopeGeneration = 0
    @ObservationIgnored private var lastScopeKey: String?
    @ObservationIgnored private var liveSeqs: Set<Int>?

    /// Pre-parses Markdown off the main actor for the newest few board posts
    /// so opening recent posts in the Post Detail reader is instantaneous
    /// without eagerly parsing dozens of offscreen posts.
    func warm(swarm: AgySwarmSnapshot?) {
        guard let swarm else {
            reset()
            return
        }
        if trackedSwarmID != swarm.id {
            reset()
            trackedSwarmID = swarm.id
        }
        forgetPosts(notIn: swarm.knownPostSeqs)
        guard warmedBoardRevision != swarm.boardRevision else { return }
        warmedBoardRevision = swarm.boardRevision
        enqueueMissingBlocks(posts: Array(swarm.boardPosts.suffix(4)))
    }

    func ensureBlocks(
        swarmID: String,
        posts: [AgySwarmSnapshot.BoardMessage]
    ) {
        if trackedSwarmID != swarmID {
            reset()
            trackedSwarmID = swarmID
        }
        enqueueMissingBlocks(posts: posts)
    }

    func parsedBlocks(for seq: Int, text: String) -> [ChatMarkdownBlock]? {
        let _ = blocksRevision
        guard let entry = blocksBySeq[seq], entry.text == text else { return nil }
        return entry.blocks
    }

    func generation(for swarmID: String, filter: ChatSwarmBoardFilter) -> Int {
        let key = "\(swarmID)|\(filter.scopeKey)"
        if lastScopeKey != key {
            lastScopeKey = key
            scopeGeneration &+= 1
        }
        return scopeGeneration
    }

    func buildState(
        swarmID: String,
        filter: ChatSwarmBoardFilter,
        posts: [AgySwarmSnapshot.BoardMessage],
        knownSeqs: Set<Int>,
        highlightedSeq: Int?
    ) -> ChatSwarmListState<Int, ChatSwarmBoardRow> {
        if trackedSwarmID != swarmID {
            reset()
            trackedSwarmID = swarmID
        }
        let gen = generation(for: swarmID, filter: filter)
        var deduped: [AgySwarmSnapshot.BoardMessage] = []
        deduped.reserveCapacity(posts.count)
        var seen: Set<Int> = []
        for post in posts where seen.insert(post.seq).inserted {
            deduped.append(post)
        }

        var items: [ChatSwarmListItem<Int, ChatSwarmBoardRow>] = []
        items.reserveCapacity(deduped.count)
        let lastIndex = deduped.count - 1

        for (index, post) in deduped.enumerated() {
            let cited = post.citedSeqs(in: knownSeqs)
            let opensDetail = post.isLongPost || post.isBrief || !cited.isEmpty
            let isFirst = index == 0
            let isLast = index == lastIndex
            let row = ChatSwarmBoardRow(
                message: post,
                citedSeqs: cited,
                opensDetail: opensDetail,
                isHighlighted: highlightedSeq == post.seq,
                isFirst: isFirst,
                isLast: isLast)
            let source = RowSource(
                message: post,
                citedSeqs: cited,
                opensDetail: opensDetail,
                isHighlighted: highlightedSeq == post.seq,
                isFirst: isFirst,
                isLast: isLast)
            let revision: Int
            if let old = rowMemos[post.seq], old.source == source {
                revision = old.revision
            } else {
                lastRowRevision &+= 1
                revision = lastRowRevision
                rowMemos[post.seq] = RowMemo(source: source, revision: revision)
            }
            items.append(
                ChatSwarmListItem(
                    id: post.seq,
                    payload: row,
                    revision: revision,
                    topSpacing: 0,
                    seed: .assistant,
                    extent: row.extent,
                    copyText: post.text.isEmpty ? nil : post.text))
        }

        forgetPosts(notIn: knownSeqs)
        return ChatSwarmListState(generation: gen, items: items)
    }

    /// Rows and parsed text of posts the board no longer holds; a filter keeps its siblings' entries.
    private func forgetPosts(notIn live: Set<Int>) {
        liveSeqs = live
        if rowMemos.keys.contains(where: { !live.contains($0) }) { rowMemos = rowMemos.filter { live.contains($0.key) } }
        if blocksBySeq.keys.contains(where: { !live.contains($0) }) {
            blocksBySeq = blocksBySeq.filter { live.contains($0.key) }
        }
        if measuredHeights.keys.contains(where: { !live.contains($0) }) {
            measuredHeights = measuredHeights.filter { live.contains($0.key) }
        }
    }

    func recordMeasuredHeight(_ height: ChatMeasuredHeight, for seq: Int) {
        if let live = liveSeqs, !live.contains(seq) { return }
        measuredHeights[seq] = height
    }

    func forgetMeasuredHeights(keeping kept: Set<Int>) {
        measuredHeights = measuredHeights.filter { kept.contains($0.key) }
    }

    deinit { parseTask?.cancel() }

    /// Brief feedback for the current board. A dismissal or a new task ID cancels the delay.
    func waitForFeedback(_ duration: Duration) async -> Bool {
        #if DEBUG
        let activity = sheetActivity
        activity.delays += 1
        activity.tasks += 1
        defer {
            activity.delays -= 1
            activity.tasks -= 1
        }
        #endif
        do {
            try await Task.sleep(for: duration)
            return true
        } catch {
            return false
        }
    }

    func settled() async {
        await parseTask?.value
    }

    /// How many entries each per-post cache holds, for the tests that keep a board open.
    var cacheCounts: (parsed: Int, rows: Int, heights: Int) {
        (blocksBySeq.count, rowMemos.count, measuredHeights.count)
    }

    /// Which posts each per-post cache holds.
    var cachedPostSeqs: (parsed: Set<Int>, rows: Set<Int>, heights: Set<Int>) {
        (Set(blocksBySeq.keys), Set(rowMemos.keys), Set(measuredHeights.keys))
    }

    func reset() {
        parseTask?.cancel()
        parseTask = nil
        trackedSwarmID = nil
        warmedBoardRevision = nil
        blocksBySeq.removeAll()
        inFlightSeqs.removeAll()
        rowMemos.removeAll()
        measuredHeights.removeAll()
        lastScopeKey = nil
        liveSeqs = nil
    }

    private func enqueueMissingBlocks(posts: [AgySwarmSnapshot.BoardMessage]) {
        var missing: [(seq: Int, key: String, source: String)] = []
        var seen: Set<Int> = []
        for post in posts where seen.insert(post.seq).inserted {
            if let existing = blocksBySeq[post.seq], existing.text == post.text {
                continue
            }
            missing.append((seq: post.seq, key: "post:\(post.seq)", source: post.text))
        }
        guard !missing.isEmpty else { return }

        // Skip cancelling an active parse if it is already covering the exact same targets.
        let alreadyCovered = missing.allSatisfy { inFlightSeqs[$0.seq] == $0.source }
        if alreadyCovered, parseTask != nil { return }

        parseTask?.cancel()
        inFlightSeqs = Dictionary(missing.map { ($0.seq, $0.source) }, uniquingKeysWith: { first, _ in first })
        let swarmID = trackedSwarmID
        let parser = self.parser
        let batch = missing.map { (key: $0.key, source: $0.source) }
        let seqByKey = Dictionary(missing.map { ($0.key, $0.seq) }, uniquingKeysWith: { first, _ in first })

        #if DEBUG
        let activity = sheetActivity
        activity.tasks += 1
        activity.parseJobsStarted += 1
        #endif
        parseTask = Task { [weak self] in
            #if DEBUG
            defer { activity.tasks -= 1 }
            #endif
            await parser.parseBatch(batch) { [weak self] entries in
                guard let self, self.trackedSwarmID == swarmID else { return }
                var changed = false
                for entry in entries {
                    guard let seq = seqByKey[entry.key] else { continue }
                    if self.inFlightSeqs[seq] == entry.source {
                        self.inFlightSeqs.removeValue(forKey: seq)
                    }
                    if let live = self.liveSeqs, !live.contains(seq) { continue }
                    if self.blocksBySeq[seq]?.text != entry.source {
                        self.blocksBySeq[seq] = (entry.source, entry.blocks)
                        changed = true
                    }
                }
                if changed {
                    self.blocksRevision &+= 1
                }
            }
        }
    }
}

// MARK: - Worker Sub-Conversation Model

enum ChatSwarmWorkerItemID: Hashable, Sendable {
    case header
    case assignment
    case statusNotice
    case entry(ChatEntryID)
}

enum ChatSwarmWorkerRow: Sendable, Equatable {
    case header(AgySwarmSnapshot.Member)
    case assignment(post: AgySwarmSnapshot.BoardMessage, isExpanded: Bool, blocks: [ChatMarkdownBlock]?)
    case loading
    case failure(String)
    case empty
    case entry(ChatEntry, isCollapsible: Bool, lineCount: Int, isExpanded: Bool, blocks: [ChatMarkdownBlock]?)
}

@MainActor
@Observable
final class ChatSwarmWorkerModel {
    private struct RowMemo {
        var payload: ChatSwarmWorkerRow
        var topSpacing: CGFloat
        var revision: Int
    }

    private(set) var blocksRevision = 0

    @ObservationIgnored private let parser = ChatSwarmMarkdownParser()
    @ObservationIgnored private var trackedMember: String?
    @ObservationIgnored private var blocksByKey: [String: (text: String, blocks: [ChatMarkdownBlock])] = [:]
    @ObservationIgnored private var inFlightKeys: [String: String] = [:]
    @ObservationIgnored private var parseTask: Task<Void, Never>?
    @ObservationIgnored private var rowMemos: [ChatSwarmWorkerItemID: RowMemo] = [:]
    @ObservationIgnored private var lastRowRevision = 0
    @ObservationIgnored private(set) var measuredHeights: [ChatSwarmWorkerItemID: ChatMeasuredHeight] = [:]
    @ObservationIgnored private var generation = 0

    static func collapseInfo(for text: String) -> (isCollapsible: Bool, lineCount: Int) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, 0) }
        let lines = AgySwarmSnapshot.BoardMessage.countLines(in: trimmed)
        let collapsible = lines >= 6 || trimmed.utf8.count > 360 || trimmed.contains("```")
        return (collapsible, lines)
    }

    func settled() async {
        await parseTask?.value
    }

    func ensureBlocks(
        memberName: String,
        assignment: AgySwarmSnapshot.BoardMessage?,
        isAssignmentExpanded: Bool,
        entries: [ChatEntry],
        expandedEntries: Set<ChatEntryID>
    ) {
        if trackedMember != memberName {
            reset(to: memberName)
        }
        var missing: [(key: String, source: String)] = []
        for entry in entries.reversed() {
            switch entry.content {
            case .assistant(let msg):
                let collapse = Self.collapseInfo(for: msg.text)
                guard !collapse.isCollapsible || expandedEntries.contains(entry.id) else { continue }
                let key = "entry:\(entry.id.rawValue)"
                if blocksByKey[key]?.text != msg.text {
                    missing.append((key: key, source: msg.text))
                }
            case .reasoning(let reasoning) where expandedEntries.contains(entry.id):
                let key = "reasoning:\(entry.id.rawValue)"
                if blocksByKey[key]?.text != reasoning.text {
                    missing.append((key: key, source: reasoning.text))
                }
            default:
                break
            }
        }
        if isAssignmentExpanded, let assignment {
            let key = "assignment:\(assignment.seq)"
            if blocksByKey[key]?.text != assignment.text {
                missing.insert((key: key, source: assignment.text), at: 0)
            }
        }
        guard !missing.isEmpty else { return }
        let alreadyCovered = missing.allSatisfy { inFlightKeys[$0.key] == $0.source }
        if alreadyCovered, parseTask != nil { return }

        parseTask?.cancel()
        inFlightKeys = Dictionary(missing.map { ($0.key, $0.source) }, uniquingKeysWith: { first, _ in first })
        let targetMember = memberName
        let parser = self.parser

        parseTask = Task { [weak self] in
            await parser.parseBatch(missing) { [weak self] built in
                guard let self, self.trackedMember == targetMember else { return }
                var changed = false
                for item in built {
                    if self.inFlightKeys[item.key] == item.source {
                        self.inFlightKeys.removeValue(forKey: item.key)
                    }
                    if self.blocksByKey[item.key]?.text != item.source {
                        self.blocksByKey[item.key] = (item.source, item.blocks)
                        changed = true
                    }
                }
                if changed {
                    self.blocksRevision &+= 1
                }
            }
        }
    }

    func buildState(
        memberName: String,
        member: AgySwarmSnapshot.Member?,
        assignment: AgySwarmSnapshot.BoardMessage?,
        isAssignmentExpanded: Bool,
        isLoading: Bool,
        failureMessage: String?,
        entries: [ChatEntry]?,
        expandedEntries: Set<ChatEntryID>
    ) -> ChatSwarmListState<ChatSwarmWorkerItemID, ChatSwarmWorkerRow> {
        let _ = blocksRevision
        if trackedMember != memberName {
            reset(to: memberName)
        }
        var items: [ChatSwarmListItem<ChatSwarmWorkerItemID, ChatSwarmWorkerRow>] = []

        func append(
            id: ChatSwarmWorkerItemID,
            payload: ChatSwarmWorkerRow,
            spacing: CGFloat,
            seed: ChatRowSeed,
            extent: ChatRowExtent?,
            copyText: String?
        ) {
            let topSpacing = items.isEmpty ? 0 : spacing
            let revision: Int
            if let old = rowMemos[id], old.payload == payload, old.topSpacing == topSpacing {
                revision = old.revision
            } else {
                lastRowRevision &+= 1
                revision = lastRowRevision
                rowMemos[id] = RowMemo(payload: payload, topSpacing: topSpacing, revision: revision)
            }
            items.append(
                ChatSwarmListItem(
                    id: id,
                    payload: payload,
                    revision: revision,
                    topSpacing: topSpacing,
                    seed: seed,
                    extent: extent,
                    copyText: copyText))
        }

        if let member {
            append(
                id: .header,
                payload: .header(member),
                spacing: 14,
                seed: .user,
                extent: nil,
                copyText: nil)
        }

        if let assignment {
            let key = "assignment:\(assignment.seq)"
            let blocks = isAssignmentExpanded ? blocks(forKey: key, text: assignment.text) : nil
            let extent =
                isAssignmentExpanded
                ? ChatRowExtent(
                    textBytes: assignment.text.utf8.count,
                    blocks: max(1, blocks?.count ?? 2),
                    chrome: 72,
                    inset: 60)
                : ChatRowExtent(textBytes: min(assignment.text.utf8.count, 140), blocks: 1, chrome: 60, inset: 88)
            append(
                id: .assignment,
                payload: .assignment(post: assignment, isExpanded: isAssignmentExpanded, blocks: blocks),
                spacing: 14,
                seed: .assistant,
                extent: extent,
                copyText: assignment.text)
        }

        if isLoading, entries == nil {
            append(id: .statusNotice, payload: .loading, spacing: 14, seed: .system, extent: nil, copyText: nil)
        } else if let failureMessage, entries == nil {
            append(
                id: .statusNotice,
                payload: .failure(failureMessage),
                spacing: 14,
                seed: .assistant,
                extent: nil,
                copyText: failureMessage)
        } else if let entries, !entries.isEmpty {
            // A run of tool calls reads as one list, so its rows stand
            // closer than a row does to prose.
            var followsTool = false
            for (idx, entry) in entries.enumerated() {
                guard Self.rendersEntry(entry) else { continue }
                let isExpanded = expandedEntries.contains(entry.id)
                let blocks: [ChatMarkdownBlock]?
                let seed: ChatRowSeed
                let extent: ChatRowExtent?
                let copyText: String?
                var isCollapsible = false
                var lineCount = 0

                switch entry.content {
                case .user(let msg):
                    let collapse = Self.collapseInfo(for: msg.displayText)
                    isCollapsible = collapse.isCollapsible
                    lineCount = collapse.lineCount
                    blocks = nil
                    seed = .user
                    if isCollapsible, !isExpanded {
                        extent = ChatRowExtent(
                            textBytes: min(msg.displayText.utf8.count, 160),
                            blocks: 1,
                            chrome: 46,
                            inset: 64)
                    } else {
                        extent = ChatRowExtent(
                            textBytes: msg.displayText.utf8.count,
                            blocks: 1,
                            chrome: isCollapsible ? 42 : 20,
                            inset: 64)
                    }
                    copyText = msg.displayText
                case .assistant(let msg):
                    let collapse = Self.collapseInfo(for: msg.text)
                    isCollapsible = collapse.isCollapsible
                    lineCount = collapse.lineCount
                    let key = "entry:\(entry.id.rawValue)"
                    seed = .assistant
                    if isCollapsible, !isExpanded {
                        blocks = nil
                        extent = ChatRowExtent(
                            textBytes: min(msg.text.utf8.count, 180),
                            blocks: 1,
                            chrome: 48,
                            inset: 56)
                    } else {
                        blocks = self.blocks(forKey: key, text: msg.text)
                        extent = ChatRowExtent(
                            textBytes: msg.text.utf8.count,
                            blocks: max(1, blocks?.count ?? (1 + msg.text.utf8.count / 180)),
                            chrome: isCollapsible ? 48 : 12,
                            inset: isCollapsible ? 56 : 32)
                    }
                    copyText = msg.text
                case .reasoning(let reasoning):
                    let key = "reasoning:\(entry.id.rawValue)"
                    blocks = isExpanded ? self.blocks(forKey: key, text: reasoning.text) : nil
                    seed = .reasoning
                    extent =
                        isExpanded
                        ? ChatRowExtent(
                            textBytes: reasoning.text.utf8.count,
                            blocks: max(1, blocks?.count ?? 2),
                            chrome: 46,
                            inset: 32)
                        : nil
                    copyText = reasoning.text
                case .tool(let tool):
                    blocks = nil
                    seed = .tool
                    extent = nil
                    let parts = [tool.title, tool.subtitle, tool.preview?.text, tool.fileChanges?.copyText]
                        .compactMap { $0 }.filter { !$0.isEmpty }
                    copyText = parts.isEmpty ? nil : parts.joined(separator: "\n\n")
                case .notice(let notice):
                    blocks = nil
                    seed = .system
                    extent = nil
                    copyText = [notice.title, notice.detail].compactMap { $0 }.joined(separator: "\n")
                case .divider(let divider):
                    blocks = nil
                    seed = .system
                    extent = nil
                    copyText = divider.detail
                case .plan, .questions:
                    continue
                }

                let isTool = seed == .tool
                append(
                    id: .entry(entry.id),
                    payload: .entry(
                        entry,
                        isCollapsible: isCollapsible,
                        lineCount: lineCount,
                        isExpanded: isExpanded,
                        blocks: blocks),
                    spacing: idx == 0 ? 14 : (isTool && followsTool ? 6 : 10),
                    seed: seed,
                    extent: extent,
                    copyText: copyText?.isEmpty == true ? nil : copyText)
                followsTool = isTool
            }
        } else {
            append(id: .statusNotice, payload: .empty, spacing: 14, seed: .assistant, extent: nil, copyText: nil)
        }

        return ChatSwarmListState(generation: generation, items: items)
    }

    func recordMeasuredHeight(_ height: ChatMeasuredHeight, for id: ChatSwarmWorkerItemID) {
        measuredHeights[id] = height
    }

    func forgetMeasuredHeights(keeping kept: Set<ChatSwarmWorkerItemID>) {
        measuredHeights = measuredHeights.filter { kept.contains($0.key) }
    }

    private func blocks(forKey key: String, text: String) -> [ChatMarkdownBlock]? {
        guard let existing = blocksByKey[key], existing.text == text else { return nil }
        return existing.blocks
    }

    private func reset(to memberName: String) {
        parseTask?.cancel()
        parseTask = nil
        trackedMember = memberName
        blocksByKey.removeAll()
        inFlightKeys.removeAll()
        rowMemos.removeAll()
        measuredHeights.removeAll()
        generation &+= 1
    }

    private static func rendersEntry(_ entry: ChatEntry) -> Bool {
        switch entry.content {
        case .reasoning(let r):
            return !r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .divider(let d):
            return !(d.detail ?? "").isEmpty
        case .plan, .questions:
            return false
        case .user, .assistant, .tool, .notice:
            return true
        }
    }
}

// MARK: - Recycling Collection View Infrastructure

struct ChatSwarmListItem<ItemID: Hashable & Sendable, Payload: Sendable>: Sendable {
    let id: ItemID
    let payload: Payload
    let revision: Int
    let topSpacing: CGFloat
    let seed: ChatRowSeed
    let extent: ChatRowExtent?
    let copyText: String?
}

struct ChatSwarmListState<ItemID: Hashable & Sendable, Payload: Sendable>: Sendable {
    let generation: Int
    let items: [ChatSwarmListItem<ItemID, Payload>]
}

struct ChatSwarmScrollRequest<ItemID: Hashable & Sendable>: Equatable, Sendable {
    let nonce: Int
    let target: ItemID
}

struct ChatSwarmListView<ItemID: Hashable & Sendable, Payload: Sendable, RowContent: View>: UIViewControllerRepresentable {
    let state: ChatSwarmListState<ItemID, Payload>
    var scrollRequest: ChatSwarmScrollRequest<ItemID>? = nil
    var disclosureAnchor: ItemID? = nil
    var initialMeasuredHeights: [ItemID: ChatMeasuredHeight] = [:]
    var onMeasure: (ItemID, ChatMeasuredHeight) -> Void = { _, _ in }
    var onForgetMeasurements: (Set<ItemID>) -> Void = { _ in }
    let accessibilityIdentifier: String
    @ViewBuilder let rowContent: @MainActor (ChatSwarmListItem<ItemID, Payload>) -> RowContent

    func makeCoordinator() -> Coordinator {
        Coordinator(lastScrollNonce: scrollRequest?.nonce)
    }

    func makeUIViewController(context: Context) -> ChatSwarmListController<ItemID, Payload, RowContent> {
        let controller = ChatSwarmListController<ItemID, Payload, RowContent>(
            accessibilityIdentifier: accessibilityIdentifier,
            rowContent: rowContent)
        controller.onMeasure = onMeasure
        controller.onForgetMeasurements = onForgetMeasurements
        controller.disclosureAnchor = disclosureAnchor
        if !initialMeasuredHeights.isEmpty {
            controller.seedMeasurements(initialMeasuredHeights)
        }
        controller.apply(state)
        if let req = scrollRequest {
            context.coordinator.lastScrollNonce = req.nonce
            controller.scrollToItem(req.target, animated: false)
        }
        return controller
    }

    func updateUIViewController(
        _ controller: ChatSwarmListController<ItemID, Payload, RowContent>,
        context: Context
    ) {
        controller.rowContent = rowContent
        controller.onMeasure = onMeasure
        controller.onForgetMeasurements = onForgetMeasurements
        controller.disclosureAnchor = disclosureAnchor
        controller.apply(state)
        if let req = scrollRequest, context.coordinator.lastScrollNonce != req.nonce {
            context.coordinator.lastScrollNonce = req.nonce
            controller.scrollToItem(req.target, animated: true)
        }
    }

    @MainActor
    final class Coordinator {
        var lastScrollNonce: Int?

        init(lastScrollNonce: Int?) {
            self.lastScrollNonce = lastScrollNonce
        }
    }
}

/// UIKit collection view controller with true cell recycling, offscreen SwiftUI
/// teardown (`didEndDisplaying`), estimated-height stability (`ChatTimelineGeometry`),
/// and bottom follow-latching (`ChatFollowLatch`).
@MainActor
final class ChatSwarmListController<ItemID: Hashable & Sendable, Payload: Sendable, RowContent: View>:
    UIViewController, UICollectionViewDataSource, UICollectionViewDelegate
{
    var rowContent: @MainActor (ChatSwarmListItem<ItemID, Payload>) -> RowContent
    var onMeasure: (ItemID, ChatMeasuredHeight) -> Void = { _, _ in }
    var onForgetMeasurements: (Set<ItemID>) -> Void = { _ in }
    var disclosureAnchor: ItemID?

    private let listAccessibilityIdentifier: String
    private let layout = ChatSwarmCollectionLayout<ItemID>()
    private lazy var collectionView = ChatSwarmCollectionView(frame: .zero, collectionViewLayout: layout)
    private var cellRegistration: UICollectionView.CellRegistration<ChatSwarmHostingCell<ItemID>, ItemID>?
    private var appliedGeneration: Int?
    private var heldState: ChatSwarmListState<ItemID, Payload>?
    private var orderedIDs: [ItemID] = []
    private var orderedItems: [ChatSwarmListItem<ItemID, Payload>] = []
    private var indexByID: [ItemID: Int] = [:]
    private(set) var structureGeneration = 0
    private var latch = ChatFollowLatch()
    private var isUpdatingRows = false
    private var pendingScrollTarget: ItemID?

    private(set) var cellBuilds = 0
    var isFollowing: Bool { latch.isFollowing }
    var timeline: UICollectionView { collectionView }
    var geometry: ChatTimelineGeometry { layout.geometry }

    var visibleItemIDs: [ItemID] {
        collectionView.indexPathsForVisibleItems
            .sorted { $0.item < $1.item }
            .compactMap { layout.id(at: $0.item) }
    }

    private static var contentInsets: UIEdgeInsets {
        UIEdgeInsets(top: 12, left: 0, bottom: 22, right: 0)
    }

    init(
        accessibilityIdentifier: String,
        rowContent: @escaping @MainActor (ChatSwarmListItem<ItemID, Payload>) -> RowContent
    ) {
        self.listAccessibilityIdentifier = accessibilityIdentifier
        self.rowContent = rowContent
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func seedMeasurements(_ saved: [ItemID: ChatMeasuredHeight]) {
        layout.seedMeasurements(saved)
    }

    override func loadView() {
        collectionView.backgroundColor = .systemGroupedBackground
        collectionView.contentInsetAdjustmentBehavior = .always
        collectionView.contentInset = Self.contentInsets
        collectionView.alwaysBounceVertical = true
        collectionView.allowsSelection = false
        collectionView.keyboardDismissMode = .interactive
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.accessibilityIdentifier = listAccessibilityIdentifier
        collectionView.delegate = self
        collectionView.shouldPin = { [weak self] in
            guard let self else { return false }
            return self.latch.isFollowing && self.pendingScrollTarget == nil
        }

        layout.itemIDs = { [weak self] in self?.orderedIDs ?? [] }
        layout.structureGeneration = { [weak self] in self?.structureGeneration ?? 0 }
        layout.rowInfo = { [weak self] id in
            guard let self, let index = self.indexByID[id], self.orderedItems.indices.contains(index) else { return nil }
            let item = self.orderedItems[index]
            var hasher = Hasher()
            hasher.combine(item.revision)
            hasher.combine(item.topSpacing)
            return (item.seed, item.extent, hasher.finalize())
        }
        layout.isFollowing = { [weak self] in self?.latch.isFollowing ?? true }
        layout.disclosureAnchor = { [weak self] in self?.disclosureAnchor }
        layout.onMeasure = { [weak self] id, measured in
            self?.onMeasure(id, measured)
        }
        layout.onForgetMeasurements = { [weak self] kept in
            self?.onForgetMeasurements(kept)
        }

        let registration = UICollectionView.CellRegistration<ChatSwarmHostingCell<ItemID>, ItemID> {
            [weak self] cell, _, id in
            guard let self, let index = self.indexByID[id], self.orderedItems.indices.contains(index) else { return }
            let item = self.orderedItems[index]
            self.cellBuilds += 1
            cell.itemID = id
            let builder = self.rowContent
            cell.contentConfiguration = UIHostingConfiguration {
                builder(item)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, item.topSpacing)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: ChatTimelineMetrics.maximumContentWidth)
                    .frame(maxWidth: .infinity)
            }
            .margins(.all, 0)
            .minSize(width: 0, height: 0)
            cell.backgroundConfiguration = .clear()
        }

        cellRegistration = registration
        collectionView.dataSource = self
        view = collectionView

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (self: Self, _: UITraitCollection) in
            self.layout.invalidateLayout()
        }
    }

    func apply(_ state: ChatSwarmListState<ItemID, Payload>) {
        loadViewIfNeeded()
        guard cellRegistration != nil else { return }

        if appliedGeneration == state.generation, isHoldingUpdatesForUserScroll {
            heldState = state
            return
        }
        heldState = nil

        guard appliedGeneration == state.generation else {
            let deduped = deduplicate(state.items)
            appliedGeneration = state.generation
            pendingScrollTarget = nil
            latch.reset()
            UIView.performWithoutAnimation {
                isUpdatingRows = true
                commitReload(ids: deduped.ids, items: deduped.items, indexByID: deduped.indexByID)
                isUpdatingRows = false
                collectionView.layoutIfNeeded()
                pinToEnd()
                // Second pass ensures cells newly realized at the bottom measure
                // to their exact heights before settling at `maxOffsetY`.
                collectionView.layoutIfNeeded()
                pinToEnd()
            }
            layout.forgetMeasurements(keeping: Set(orderedIDs))
            return
        }

        // Fast indexed pass when item count matches: avoid rebuilding dictionaries
        // on unchanged or same-structure reconfigure ticks.
        var sameStructure = (state.items.count == orderedItems.count)
        var changedIDs: [ItemID] = []
        var changedIndices: [Int] = []
        if sameStructure {
            for index in 0..<state.items.count {
                let next = state.items[index]
                let prev = orderedItems[index]
                if next.id != prev.id {
                    sameStructure = false
                    break
                }
                if next.revision != prev.revision || next.topSpacing != prev.topSpacing {
                    changedIDs.append(next.id)
                    changedIndices.append(index)
                }
            }
        }

        if sameStructure {
            if changedIndices.isEmpty { return }
            let anchor = captureAnchor()
            let heightsBefore = rowHeights(changedIDs)
            orderedItems = state.items
            UIView.performWithoutAnimation {
                layout.updateAnchor = anchor
                isUpdatingRows = true
                if collectionView.numberOfSections > 0,
                    collectionView.numberOfItems(inSection: 0) == orderedIDs.count
                {
                    collectionView.reconfigureItems(at: changedIndices.map { IndexPath(item: $0, section: 0) })
                } else {
                    structureGeneration += 1
                    collectionView.reloadData()
                }
                isUpdatingRows = false
                layout.updateAnchor = nil
                collectionView.layoutIfNeeded()
                restore(anchor)
                collectionView.layoutIfNeeded()
                restore(anchor)
            }
            redrawResizedRows(changedIDs, heightsBefore: heightsBefore)
            if disclosureAnchor != nil {
                latch.disclosureSettled(
                    isAtEnd: ChatFollowLatch.isAtEnd(
                        offset: collectionView.contentOffset.y,
                        maxOffset: collectionView.maxOffsetY))
            }
            return
        }

        var nextIDs: [ItemID] = []
        var nextItems: [ChatSwarmListItem<ItemID, Payload>] = []
        var nextIndexByID: [ItemID: Int] = [:]
        changedIDs.removeAll(keepingCapacity: true)
        nextIDs.reserveCapacity(state.items.count)
        nextItems.reserveCapacity(state.items.count)
        nextIndexByID.reserveCapacity(state.items.count)
        for item in state.items {
            if nextIndexByID[item.id] == nil {
                let pos = nextIDs.count
                nextIDs.append(item.id)
                nextItems.append(item)
                nextIndexByID[item.id] = pos
                if let oldIndex = indexByID[item.id] {
                    let old = orderedItems[oldIndex]
                    if old.revision != item.revision || old.topSpacing != item.topSpacing {
                        changedIDs.append(item.id)
                    }
                }
            }
        }

        let anchor = captureAnchor()
        let heightsBefore = rowHeights(changedIDs)
        let previousIDs = orderedIDs
        let plan = ChatTimelineDiff.plan(from: previousIDs, to: nextIDs)
        var mayHaveRemovedItems = true

        UIView.performWithoutAnimation {
            layout.updateAnchor = anchor
            isUpdatingRows = true
            switch plan {
            case .noChange:
                mayHaveRemovedItems = false
                orderedItems = nextItems
                let paths = changedIDs.compactMap { indexByID[$0].map { IndexPath(item: $0, section: 0) } }
                if !paths.isEmpty {
                    if collectionView.numberOfSections > 0,
                        collectionView.numberOfItems(inSection: 0) == orderedIDs.count
                    {
                        collectionView.reconfigureItems(at: paths)
                    } else {
                        structureGeneration += 1
                        collectionView.reloadData()
                    }
                }
            case .reload:
                commitReload(ids: nextIDs, items: nextItems, indexByID: nextIndexByID)
            case .batch(let deletes, let inserts):
                mayHaveRemovedItems = !deletes.isEmpty
                let canBatch =
                    !previousIDs.isEmpty
                    && !nextIDs.isEmpty
                    && collectionView.numberOfSections > 0
                    && collectionView.numberOfItems(inSection: 0) == previousIDs.count
                if canBatch {
                    collectionView.performBatchUpdates {
                        self.orderedIDs = nextIDs
                        self.orderedItems = nextItems
                        self.indexByID = nextIndexByID
                        self.structureGeneration += 1
                        if !deletes.isEmpty {
                            collectionView.deleteItems(at: deletes.map { IndexPath(item: $0, section: 0) })
                        }
                        if !inserts.isEmpty {
                            collectionView.insertItems(at: inserts.map { IndexPath(item: $0, section: 0) })
                        }
                    }
                    if !changedIDs.isEmpty {
                        let insertedSet = Set(inserts)
                        var reconfigurePaths: [IndexPath] = []
                        reconfigurePaths.reserveCapacity(changedIDs.count)
                        for id in changedIDs {
                            if let index = indexByID[id], !insertedSet.contains(index) {
                                reconfigurePaths.append(IndexPath(item: index, section: 0))
                            }
                        }
                        if !reconfigurePaths.isEmpty {
                            collectionView.reconfigureItems(at: reconfigurePaths)
                        }
                    }
                } else {
                    commitReload(ids: nextIDs, items: nextItems, indexByID: nextIndexByID)
                }
            }
            isUpdatingRows = false
            layout.updateAnchor = nil
            collectionView.layoutIfNeeded()
            restore(anchor)
            collectionView.layoutIfNeeded()
            restore(anchor)
        }

        redrawResizedRows(changedIDs, heightsBefore: heightsBefore)
        if disclosureAnchor != nil {
            latch.disclosureSettled(
                isAtEnd: ChatFollowLatch.isAtEnd(
                    offset: collectionView.contentOffset.y,
                    maxOffset: collectionView.maxOffsetY))
        }
        if mayHaveRemovedItems {
            layout.forgetMeasurements(keeping: Set(orderedIDs))
        }
    }

    private func deduplicate(
        _ items: [ChatSwarmListItem<ItemID, Payload>]
    ) -> (ids: [ItemID], items: [ChatSwarmListItem<ItemID, Payload>], indexByID: [ItemID: Int]) {
        var ids: [ItemID] = []
        var uniqueItems: [ChatSwarmListItem<ItemID, Payload>] = []
        var map: [ItemID: Int] = [:]
        ids.reserveCapacity(items.count)
        uniqueItems.reserveCapacity(items.count)
        map.reserveCapacity(items.count)
        for item in items where map[item.id] == nil {
            map[item.id] = ids.count
            ids.append(item.id)
            uniqueItems.append(item)
        }
        return (ids, uniqueItems, map)
    }

    private func commitReload(
        ids: [ItemID],
        items: [ChatSwarmListItem<ItemID, Payload>],
        indexByID: [ItemID: Int]
    ) {
        orderedIDs = ids
        orderedItems = items
        self.indexByID = indexByID
        structureGeneration += 1
        collectionView.reloadData()
    }

    func scrollToItem(_ id: ItemID, animated: Bool) {
        loadViewIfNeeded()
        guard let index = layout.index(of: id) else { return }
        pendingScrollTarget = id
        if index < max(0, orderedIDs.count - 1) {
            latch.disclosureSettled(isAtEnd: false)
        } else {
            latch.reset()
        }
        collectionView.layoutIfNeeded()
        let targetY = centeredOffsetY(forIndex: index)
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
        if !animated {
            collectionView.layoutIfNeeded()
            let refinedY = centeredOffsetY(forIndex: index)
            if abs(collectionView.contentOffset.y - refinedY) >= 1 {
                collectionView.setContentOffset(CGPoint(x: 0, y: refinedY), animated: false)
            }
            pendingScrollTarget = nil
        }
    }

    private func centeredOffsetY(forIndex index: Int) -> CGFloat {
        let minY = layout.geometry.minY(at: index)
        let height = layout.geometry.height(at: index)
        let visibleHeight = ChatSwarmCollectionLayout<ItemID>.visibleHeight(of: collectionView)
        let rawY: CGFloat
        if height >= visibleHeight * 0.85 {
            // Long cards align near their top header rather than burying `#seq` above screen.
            rawY = minY - collectionView.adjustedContentInset.top - 12
        } else {
            rawY = minY - collectionView.adjustedContentInset.top - max(0, (visibleHeight - height) / 2)
        }
        return min(max(rawY, collectionView.minOffsetY), collectionView.maxOffsetY)
    }

    private func pinToEnd() {
        collectionView.contentOffset.y = collectionView.maxOffsetY
    }

    private func captureAnchor() -> (id: ItemID, distance: CGFloat)? {
        guard !latch.isFollowing else { return nil }
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        if let disc = disclosureAnchor, let idx = layout.index(of: disc) {
            return (disc, layout.geometry.minY(at: idx) - visibleTop)
        }
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        guard let anchor = layout.geometry.readingAnchor(visibleTop: visibleTop, visibleBottom: visibleBottom),
            let id = layout.id(at: anchor.index)
        else { return nil }
        return (id, anchor.minY - visibleTop)
    }

    private var isHoldingUpdatesForUserScroll: Bool {
        ChatFollowLatch.shouldHoldUpdate(
            isHeldPastEnd: false,
            isHeldPastStart: false,
            sameGeneration: true,
            isHoldingTopJump: false,
            isUserScrolling: latch.isUserScrolling,
            isTracking: collectionView.isTracking,
            isDecelerating: collectionView.isDecelerating)
    }

    private func releaseHoldIfBack() {
        guard !isHoldingUpdatesForUserScroll, let state = heldState else { return }
        heldState = nil
        apply(state)
    }

    private func restore(_ anchor: (id: ItemID, distance: CGFloat)?) {
        if latch.isFollowing, pendingScrollTarget == nil {
            pinToEnd()
            return
        }
        guard let anchor, let index = layout.index(of: anchor.id) else { return }
        let targetY = layout.geometry.minY(at: index) - anchor.distance - collectionView.adjustedContentInset.top
        collectionView.contentOffset.y = min(max(targetY, collectionView.minOffsetY), collectionView.maxOffsetY)
    }

    private func rowHeights(_ ids: [ItemID]) -> [ItemID: CGFloat] {
        var heights: [ItemID: CGFloat] = [:]
        for id in ids {
            if let index = layout.index(of: id) {
                heights[id] = layout.geometry.height(at: index)
            }
        }
        return heights
    }

    private func redrawResizedRows(_ ids: [ItemID], heightsBefore: [ItemID: CGFloat]) {
        let resized = ids.filter { id in
            guard let before = heightsBefore[id], let index = layout.index(of: id) else { return false }
            return abs(layout.geometry.height(at: index) - before) >= 0.5
        }
        guard !resized.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for id in resized {
                guard let index = self.layout.index(of: id),
                    let cell = self.collectionView.cellForItem(at: IndexPath(item: index, section: 0))
                else { continue }
                cell.contentView.setNeedsLayout()
                cell.contentView.layoutIfNeeded()
            }
        }
    }

    // MARK: UIScrollViewDelegate & UICollectionViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        pendingScrollTarget = nil
        disclosureAnchor = nil
        latch.userScrollBegan()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isUpdatingRows else { return }
        let atEnd = ChatFollowLatch.isAtEnd(
            offset: collectionView.contentOffset.y,
            maxOffset: collectionView.maxOffsetY)
        latch.scrolled(isAtEnd: atEnd)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard !decelerate else { return }
        latch.userScrollEnded(
            isAtEnd: ChatFollowLatch.isAtEnd(
                offset: collectionView.contentOffset.y,
                maxOffset: collectionView.maxOffsetY))
        releaseHoldIfBack()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        latch.userScrollEnded(
            isAtEnd: ChatFollowLatch.isAtEnd(
                offset: collectionView.contentOffset.y,
                maxOffset: collectionView.maxOffsetY) && !scrollView.isTracking)
        releaseHoldIfBack()
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        pendingScrollTarget = nil
        disclosureAnchor = nil
        latch.userScrollBegan()
        return true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        latch.userScrollEnded(
            isAtEnd: ChatFollowLatch.isAtEnd(
                offset: collectionView.contentOffset.y,
                maxOffset: collectionView.maxOffsetY))
        releaseHoldIfBack()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if let target = pendingScrollTarget, let index = layout.index(of: target) {
            pendingScrollTarget = nil
            collectionView.layoutIfNeeded()
            let refinedY = centeredOffsetY(forIndex: index)
            if abs(collectionView.contentOffset.y - refinedY) >= 2 {
                collectionView.setContentOffset(CGPoint(x: 0, y: refinedY), animated: false)
            }
        }
    }

    // MARK: UICollectionViewDataSource

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        1
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        orderedIDs.count
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        guard let cellRegistration, orderedIDs.indices.contains(indexPath.item) else {
            return UICollectionViewCell()
        }
        return collectionView.dequeueConfiguredReusableCell(
            using: cellRegistration, for: indexPath, item: orderedIDs[indexPath.item])
    }

    /// Only tear down cells for items that left the data source. A cell that
    /// merely scrolled outside the viewport stays in UIKit's prepared cache
    /// and may be brought back onscreen without calling `cellForItemAt`.
    func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        guard let hosting = cell as? ChatSwarmHostingCell<ItemID>,
            let id = hosting.itemID,
            indexByID[id] == nil
        else { return }
        hosting.itemID = nil
        hosting.contentConfiguration = nil
    }

    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard indexPaths.count == 1,
            let indexPath = indexPaths.first,
            orderedIDs.indices.contains(indexPath.item),
            orderedItems.indices.contains(indexPath.item),
            let text = orderedItems[indexPath.item].copyText,
            !text.isEmpty
        else { return nil }

        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = text
                },
                UIAction(
                    title: String(localized: "Select Text"),
                    image: UIImage(systemName: "selection.pin.in.out")
                ) { [weak self] _ in
                    guard let self else { return }
                    TerminalTextSelectionPresenter.present(
                        text: text,
                        font: .preferredFont(
                            forTextStyle: .body,
                            compatibleWith: self.collectionView.traitCollection),
                        adjustsFontForContentSizeCategory: true,
                        accessibilityIdentifier: "chat.swarm.text-selection",
                        from: self.collectionView)
                },
            ])
        }
    }
}

final class ChatSwarmCollectionView: UICollectionView {
    var shouldPin: () -> Bool = { false }

    var minOffsetY: CGFloat { -adjustedContentInset.top }

    var maxOffsetY: CGFloat {
        max(minOffsetY, contentSize.height + adjustedContentInset.bottom - bounds.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard shouldPin() else { return }
        let end = maxOffsetY
        if abs(contentOffset.y - end) > 0.25 {
            contentOffset.y = end
        }
    }
}

final class ChatSwarmHostingCell<ItemID: Hashable & Sendable>: UICollectionViewCell {
    var itemID: ItemID?

    override var safeAreaInsets: UIEdgeInsets {
        let insets = super.safeAreaInsets
        return UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        guard let fitted = layoutAttributes.copy() as? UICollectionViewLayoutAttributes else {
            return layoutAttributes
        }
        let size = contentView.systemLayoutSizeFitting(
            CGSize(width: layoutAttributes.size.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel)
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        fitted.size.height = (size.height * scale).rounded(.up) / scale
        return fitted
    }
}

/// Vertical self-sizing collection view layout backed by `ChatTimelineGeometry`,
/// keeping content top-aligned when short (`visibleHeight = 0`) and anchoring
/// visible content cleanly when offscreen/above-viewport items self-size.
@MainActor
final class ChatSwarmCollectionLayout<ItemID: Hashable & Sendable>: UICollectionViewLayout {
    var itemIDs: () -> [ItemID] = { [] }
    /// Monotonically incremented only when `itemIDs()` changes structurally.
    /// When unchanged alongside width and size category, `prepare()` skips
    /// O(N) ID comparisons on streaming reconfigures.
    var structureGeneration: () -> Int = { 0 }
    var rowInfo: (ItemID) -> (seed: ChatRowSeed, extent: ChatRowExtent?, revision: Int)? = { _ in nil }
    var isFollowing: () -> Bool = { true }
    var disclosureAnchor: () -> ItemID? = { nil }
    var onMeasure: ((ItemID, ChatMeasuredHeight) -> Void)?
    var onForgetMeasurements: ((Set<ItemID>) -> Void)?
    var updateAnchor: (id: ItemID, distance: CGFloat)?

    private struct MetricsKey: Equatable {
        let width: CGFloat
        let sizeCategory: UIContentSizeCategory
    }

    private(set) var geometry = ChatTimelineGeometry()
    private var ids: [ItemID] = []
    private var indexByID: [ItemID: Int] = [:]
    private var measured: [ItemID: ChatMeasuredHeight] = [:]
    private var measuredStamps: [ItemID: UInt64] = [:]
    private var measuredOrder: [(id: ItemID, stamp: UInt64)] = []
    private var measuredOrderHead = 0
    private var nextMeasuredStamp: UInt64 = 0
    private let maximumMeasuredEntries: Int
    private var width: CGFloat = 0
    private var metricsKey: MetricsKey?
    private var lastStructureGeneration = -1
    private var contentSizeCategory = ""
    private var textWidth: CGFloat = 0
    private var textMetrics = ChatTextMetrics.standard

    init(maximumMeasuredEntries: Int = 4_000) {
        self.maximumMeasuredEntries = max(1, maximumMeasuredEntries)
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    var measuredCount: Int { measured.count }

    func hasMeasuredHeight(for id: ItemID) -> Bool {
        measured[id] != nil
    }

    func index(of id: ItemID) -> Int? {
        indexByID[id]
    }

    func id(at index: Int) -> ItemID? {
        ids.indices.contains(index) ? ids[index] : nil
    }

    func seedMeasurements(_ saved: [ItemID: ChatMeasuredHeight]) {
        measured.reserveCapacity(min(maximumMeasuredEntries, measured.count + saved.count))
        measuredStamps.reserveCapacity(min(maximumMeasuredEntries, measuredStamps.count + saved.count))
        for (id, entry) in saved where measured[id] == nil {
            measured[id] = entry
            touchMeasuredOrder(id)
        }
        evictMeasuredOverflow()
    }

    func forgetMeasurements(keeping kept: Set<ItemID>) {
        if measured.count > kept.count || measured.keys.contains(where: { !kept.contains($0) }) {
            measured = measured.filter { kept.contains($0.key) }
            measuredStamps = measuredStamps.filter { measured[$0.key] != nil }
            compactMeasuredOrderIfNeeded()
        }
        evictMeasuredOverflow()
        onForgetMeasurements?(kept)
    }

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        let width = max(0, collectionView.bounds.width)
        let traits = collectionView.traitCollection
        let nextKey = MetricsKey(
            width: width,
            sizeCategory: traits.preferredContentSizeCategory)
        let metricsUnchanged = (nextKey == metricsKey)
        let generation = structureGeneration()
        if metricsUnchanged, generation > 0, generation == lastStructureGeneration {
            geometry.visibleHeight = 0
            return
        }
        let ids = itemIDs()
        if metricsUnchanged, ids.count > self.ids.count, !self.ids.isEmpty,
            ids.prefix(self.ids.count).elementsEqual(self.ids)
        {
            // Fast path: pure tail append at unchanged width/traits -> O(delta * log M).
            let oldCount = self.ids.count
            self.ids = ids
            lastStructureGeneration = generation
            var extraHeights: [CGFloat] = []
            extraHeights.reserveCapacity(ids.count - oldCount)
            for index in oldCount..<ids.count {
                let id = ids[index]
                if indexByID[id] == nil {
                    indexByID[id] = index
                }
                extraHeights.append(estimatedHeight(for: id))
            }
            geometry.appendHeights(extraHeights)
        } else if !metricsUnchanged || ids != self.ids {
            self.ids = ids
            self.width = width
            if !metricsUnchanged {
                metricsKey = nextKey
                contentSizeCategory = nextKey.sizeCategory.rawValue
                textWidth = max(
                    0,
                    min(width, ChatTimelineMetrics.maximumContentWidth) - 2 * ChatTimelineMetrics.horizontalPadding)
                let standard = ChatTextMetrics.standard
                textMetrics = ChatTextMetrics(
                    pointSize: UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize,
                    lineHeight: UIFontMetrics(forTextStyle: .body).scaledValue(
                        for: standard.lineHeight,
                        compatibleWith: traits))
            }
            lastStructureGeneration = generation
            indexByID = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            geometry.setHeights(ids.map(estimatedHeight))
        } else {
            lastStructureGeneration = generation
        }
        geometry.visibleHeight = 0
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: width, height: geometry.totalHeight)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        geometry.indices(from: rect.minY, to: rect.maxY).map(attributes(at:))
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, indexPath.item < geometry.count else { return nil }
        return attributes(at: indexPath.item)
    }

    override func targetContentOffset(forProposedContentOffset proposedContentOffset: CGPoint) -> CGPoint {
        guard let anchor = updateAnchor, let index = indexByID[anchor.id], let collectionView else {
            return super.targetContentOffset(forProposedContentOffset: proposedContentOffset)
        }
        let insets = collectionView.adjustedContentInset
        let start = -insets.top
        let end = max(start, geometry.totalHeight + insets.bottom - collectionView.bounds.height)
        return CGPoint(
            x: proposedContentOffset.x,
            y: min(max(geometry.minY(at: index) - anchor.distance - insets.top, start), end))
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.size != collectionView?.bounds.size
    }

    override func shouldInvalidateLayout(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> Bool {
        let index = preferredAttributes.indexPath.item
        guard preferredAttributes.representedElementCategory == .cell, index < geometry.count else {
            return false
        }
        guard abs(preferredAttributes.size.height - geometry.height(at: index)) >= 0.5 else {
            record(preferredAttributes.size.height, at: index)
            return false
        }
        return true
    }

    override func invalidationContext(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(
            forPreferredLayoutAttributes: preferredAttributes,
            withOriginalAttributes: originalAttributes)
        let index = preferredAttributes.indexPath.item
        guard let collectionView, index < geometry.count else { return context }
        let anchor = isFollowing() ? nil : stableAnchor(in: collectionView)
        record(preferredAttributes.size.height, at: index)
        let delta = geometry.setHeight(preferredAttributes.size.height, at: index)
        context.contentSizeAdjustment = CGSize(width: 0, height: delta)
        let adjustment = geometry.offsetAdjustment(restoring: anchor)
        if adjustment != 0 {
            context.contentOffsetAdjustment = CGPoint(x: 0, y: adjustment)
        }
        return context
    }

    private func stableAnchor(in collectionView: UICollectionView) -> ChatTimelineAnchor? {
        if let id = disclosureAnchor(), let index = indexByID[id] {
            return ChatTimelineAnchor(index: index, minY: geometry.minY(at: index))
        }
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        return geometry.readingAnchor(visibleTop: visibleTop, visibleBottom: visibleBottom)
    }

    private func attributes(at index: Int) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
        attributes.frame = CGRect(
            x: 0,
            y: geometry.minY(at: index),
            width: width,
            height: geometry.height(at: index))
        return attributes
    }

    private func record(_ height: CGFloat, at index: Int) {
        guard let id = id(at: index), let info = rowInfo(id) else { return }
        let entry = ChatMeasuredHeight(
            height: height,
            width: width,
            contentSizeCategory: contentSizeCategory,
            revision: info.revision)
        measured[id] = entry
        touchMeasuredOrder(id)
        evictMeasuredOverflow()
        onMeasure?(id, entry)
    }

    private func touchMeasuredOrder(_ id: ItemID) {
        nextMeasuredStamp &+= 1
        measuredStamps[id] = nextMeasuredStamp
        measuredOrder.append((id, nextMeasuredStamp))
        compactMeasuredOrderIfNeeded()
    }

    private func evictMeasuredOverflow() {
        guard measured.count > maximumMeasuredEntries else { return }
        while measured.count > maximumMeasuredEntries, measuredOrderHead < measuredOrder.count {
            let entry = measuredOrder[measuredOrderHead]
            measuredOrderHead += 1
            if measuredStamps[entry.id] == entry.stamp {
                measured.removeValue(forKey: entry.id)
                measuredStamps.removeValue(forKey: entry.id)
            }
        }
        compactMeasuredOrderIfNeeded()
    }

    private func compactMeasuredOrderIfNeeded() {
        let liveSpan = measuredOrder.count - measuredOrderHead
        if measuredOrderHead >= 1024, measuredOrderHead * 2 >= measuredOrder.count {
            measuredOrder.removeFirst(measuredOrderHead)
            measuredOrderHead = 0
        } else if liveSpan > max(512, measured.count * 4) {
            var compacted: [(id: ItemID, stamp: UInt64)] = []
            compacted.reserveCapacity(measured.count)
            for idx in measuredOrderHead..<measuredOrder.count {
                let entry = measuredOrder[idx]
                if measuredStamps[entry.id] == entry.stamp {
                    compacted.append(entry)
                }
            }
            measuredOrder = compacted
            measuredOrderHead = 0
        }
    }

    private func estimatedHeight(for id: ItemID) -> CGFloat {
        if let cached = measured[id], cached.height.isFinite, cached.height > 0 {
            return cached.height
        }
        guard let info = rowInfo(id) else { return ChatRowSeed.system.height }
        return ChatHeightEstimate(
            cached: measured[id],
            seed: info.seed,
            extent: info.extent,
            textWidth: textWidth,
            metrics: textMetrics,
            width: width,
            contentSizeCategory: contentSizeCategory,
            revision: info.revision
        ).height
    }

    static func visibleHeight(of collectionView: UICollectionView) -> CGFloat {
        let insets = collectionView.adjustedContentInset
        return max(0, collectionView.bounds.height - insets.top - insets.bottom)
    }
}
