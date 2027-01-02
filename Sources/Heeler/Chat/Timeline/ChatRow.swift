import CoreGraphics
import Foundation

/// One row's identity in the Chat timeline.
enum ChatRowID: Hashable, Sendable {
    /// A transcript entry.
    case entry(ChatEntryID)
    /// A message sent from Chat that the transcript does not show yet.
    case pending(UUID)
    /// The top row while earlier history can load, is loading, or failed.
    case olderHistory
    /// The running turn's header. Only the newest turn runs.
    case liveTurn
    /// A finished turn's fold, by the first entry of its final answer,
    /// which earlier history arriving above does not move.
    case turn(ChatEntryID)
    /// A settled tool group, by its last call: only earlier history can
    /// add calls to it, and those come before.
    case group(ChatEntryID)
    /// A running tool group, by its first call: it grows at its end. Kept
    /// apart from the settled id, so a group opened while it ran settles
    /// closed.
    case liveGroup(ChatEntryID)

    /// Whether the row folds others away rather than showing an entry.
    var isHeader: Bool {
        switch self {
        case .liveTurn, .turn, .group, .liveGroup: true
        case .entry, .pending, .olderHistory: false
        }
    }
}

/// A message sent from Chat, shown at the end of the timeline until the
/// transcript records it.
struct ChatPendingEcho: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case sending
        case sent
        /// Sent a while ago, and the transcript still does not show it.
        case unconfirmed
        /// A herdr-core step got no answer, so it may or may not have reached
        /// the Agent, and the transcript does not show it.
        case outcomeUnknown
        case failed(String)
        /// The text stayed in the Agent's input box. Never resent.
        case notDelivered
        /// The text went back to the Agent's input box and has left it
        /// since, never delivered.
        case discarded
        /// Delivered, and the program declined it on screen, as given here.
        case refused(String)
        /// Delivered, and the program recorded it in another session.
        case misdirected
    }

    let id: UUID
    let text: String
    var state: State
    var stagedImagePaths: [String] = []
}

/// One row of the timeline, ready to draw. Assistant Markdown is parsed
/// before the row reaches the main actor.
struct ChatRow: Identifiable, Sendable {
    enum Content: Sendable {
        case user(ChatUserMessage)
        case assistant(source: String, blocks: [ChatMarkdownBlock])
        case reasoning(ChatReasoning)
        case tool(ChatToolActivity)
        case plan(ChatPlan, blocks: [ChatMarkdownBlock])
        case questions([ChatQuestion])
        case notice(ChatNotice)
        case divider(ChatDivider)
        case pending(ChatPendingEcho)
        case olderHistory(ChatOlderHistory)
        case turnHeader(ChatTurnHeader)
        case toolGroup(ChatToolGroup)

        /// Whether the row is one of the tool rows, and which kind: one that opens (a
        /// call with details to show, a group's header, reasoning with text, a turn's
        /// fold) is a tap target, drawn at its content in compact and 44 pt in
        /// comfortable, and a plain one is 28 pt. Nil for anything else.
        var toolRowKind: ChatToolRowKind? {
            switch self {
            case .toolGroup: .actionable
            case .tool(let tool):
                tool.hasExpandableDetails || tool.title.contains(where: \.isNewline) ? .actionable : .passive
            case .reasoning(let reasoning): reasoning.text.isEmpty ? .passive : .actionable
            case .turnHeader(let header): header.isFoldable ? .actionable : .passive
            case .notice(let notice) where notice.isCollapsibleDetail: .actionable
            default: nil
            }
        }
    }

    /// Immutable row payload boxed behind one ARC reference so `[ChatRow]`
    /// copies during projection and builder updates move ~40 bytes with 1
    /// retain instead of ~350 bytes with 15+ retains, and unchanged rows can
    /// be identified in O(1) by pointer identity.
    private final class Storage: @unchecked Sendable {
        let id: ChatRowID
        let content: Content
        let revision: Int
        let precomputedMarkedText: AttributedString?
        let precomputedMessageImages: [ChatImageLink.Reference]?
        let precomputedHTMLPaths: [String]
        let precomputedInlineDiffs: [String: ChatFileDiff]
        let precomputedMinimumLines: Int?
        let precomputedUserDisplayedBytes: Int?
        let precomputedMarkdown: [UInt64: ChatMarkdownBlockPayload]

        init(
            id: ChatRowID,
            content: Content,
            revision: Int,
            precomputedMarkedText: AttributedString?,
            precomputedMessageImages: [ChatImageLink.Reference]?,
            precomputedHTMLPaths: [String],
            precomputedInlineDiffs: [String: ChatFileDiff],
            precomputedMinimumLines: Int?,
            precomputedUserDisplayedBytes: Int?,
            precomputedMarkdown: [UInt64: ChatMarkdownBlockPayload]
        ) {
            self.id = id
            self.content = content
            self.revision = revision
            self.precomputedMarkedText = precomputedMarkedText
            self.precomputedMessageImages = precomputedMessageImages
            self.precomputedHTMLPaths = precomputedHTMLPaths
            self.precomputedInlineDiffs = precomputedInlineDiffs
            self.precomputedMinimumLines = precomputedMinimumLines
            self.precomputedUserDisplayedBytes = precomputedUserDisplayedBytes
            self.precomputedMarkdown = precomputedMarkdown
        }
    }

    private let storage: Storage

    var id: ChatRowID { storage.id }
    var content: Content { storage.content }
    /// Changes exactly when `content` does, so a height measured for one
    /// revision is never taken for another.
    var revision: Int { storage.revision }
    /// Space above the row: tight within a turn, looser between turns.
    var topSpacing: CGFloat
    /// The kind of tool row the row before this one is, if it is one: its height
    /// already leaves blank room above and below its line. Set from the rows
    /// that are shown (`ChatTimelineProjection.applyAdjacency`), never before.
    var followsToolRow: ChatToolRowKind?
    /// Shown inside an open tool group, under its header.
    var isNested: Bool
    /// The model's text inside an open turn fold, which reads as the
    /// process rather than the answer.
    var isMuted: Bool
    /// Pre-marked `AttributedString` for user and pending bubbles, computed
    /// off `@MainActor` in `ChatRowBuilder`.
    var precomputedMarkedText: AttributedString? { storage.precomputedMarkedText }
    /// Pre-extracted image/video references, computed off `@MainActor` in
    /// `ChatRowBuilder`.
    var precomputedMessageImages: [ChatImageLink.Reference]? { storage.precomputedMessageImages }
    /// Pre-extracted `.html`/`.htm` file links from assistant Markdown blocks,
    /// computed off `@MainActor` in `ChatRowBuilder`.
    var precomputedHTMLPaths: [String] { storage.precomputedHTMLPaths }
    /// Pre-built inline file diffs (up to `ChatFileChanges.rowLimits`) keyed
    /// by recorded file path, computed off `@MainActor` in `ChatRowBuilder`.
    var precomputedInlineDiffs: [String: ChatFileDiff] { storage.precomputedInlineDiffs }
    /// Pre-counted structural line minimums for height estimation, computed off
    /// `@MainActor` in `ChatRowBuilder` so layout never scans UTF-8 bytes on the
    /// main thread.
    var precomputedMinimumLines: Int? { storage.precomputedMinimumLines }
    /// Pre-computed displayed UTF-8 byte count for user bubbles.
    var precomputedUserDisplayedBytes: Int? { storage.precomputedUserDisplayedBytes }
    /// What drawing the blocks new to this revision needs, by `renderID`,
    /// computed off `@MainActor` in `ChatRowBuilder`.
    var precomputedMarkdown: [UInt64: ChatMarkdownBlockPayload] { storage.precomputedMarkdown }

    init(
        id: ChatRowID,
        content: Content,
        revision: Int,
        topSpacing: CGFloat,
        followsToolRow: ChatToolRowKind? = nil,
        isNested: Bool = false,
        isMuted: Bool = false,
        precomputedMarkedText: AttributedString? = nil,
        precomputedMessageImages: [ChatImageLink.Reference]? = nil,
        precomputedHTMLPaths: [String] = [],
        precomputedInlineDiffs: [String: ChatFileDiff] = [:],
        precomputedMinimumLines: Int? = nil,
        precomputedUserDisplayedBytes: Int? = nil,
        precomputedMarkdown: [UInt64: ChatMarkdownBlockPayload] = [:]
    ) {
        self.storage = Storage(
            id: id,
            content: content,
            revision: revision,
            precomputedMarkedText: precomputedMarkedText,
            precomputedMessageImages: precomputedMessageImages,
            precomputedHTMLPaths: precomputedHTMLPaths,
            precomputedInlineDiffs: precomputedInlineDiffs,
            precomputedMinimumLines: precomputedMinimumLines,
            precomputedUserDisplayedBytes: precomputedUserDisplayedBytes,
            precomputedMarkdown: precomputedMarkdown)
        self.topSpacing = topSpacing
        self.followsToolRow = followsToolRow
        self.isNested = isNested
        self.isMuted = isMuted
    }

    /// O(1) pointer identity check for the immutable row payload (id, content,
    /// revision, and precomputed metadata).
    func hasSameStorage(as other: ChatRow) -> Bool {
        storage === other.storage
    }

    /// Whether the row's cell is pure UIKit (`ChatMarkdownRowContentView`)
    /// rather than hosted SwiftUI: an answer with no page cards under it.
    var drawsNativeMarkdown: Bool { Self.drawsNativeMarkdown(content, htmlPaths: precomputedHTMLPaths) }

    static func drawsNativeMarkdown(_ content: Content, htmlPaths: [String]) -> Bool {
        guard case .assistant = content else { return false }
        return htmlPaths.isEmpty
    }

    var seed: ChatRowSeed {
        switch content {
        case .user: .user
        case .assistant, .plan, .questions: .assistant
        case .reasoning: .reasoning
        case .tool: .tool
        case .notice, .divider, .turnHeader: .system
        case .pending: .pending
        case .olderHistory: .olderStatus
        case .toolGroup: .tool
        }
    }

    func topSpacing(in density: AgentDisplayDensity, percent: Int = 100) -> CGFloat {
        let slack =
            density.toolRowSlack(content.toolRowKind, percent: percent)
            + density.toolRowSlack(followsToolRow, percent: percent)
        if case .turnHeader = content {
            return density.timelineGap(topSpacing, startsTurn: true, percent: percent, slack: slack)
        }
        return density.timelineGap(topSpacing, percent: percent, slack: slack)
    }

    /// The text the row wraps, for the layout's first guess at its height.
    /// Nil for a row whose height does not follow its text: a plain tool call
    /// stays a line or two whatever it ran.
    var extent: ChatRowExtent? { extent(in: .comfortable) }

    func extent(in density: AgentDisplayDensity, percent: Int = 100) -> ChatRowExtent? {
        let topSpacing = self.topSpacing(in: density, percent: percent)
        switch content {
        case .assistant(let source, let blocks):
            return ChatRowExtent(
                textBytes: source.utf8.count, blocks: blocks.count, chrome: topSpacing,
                minimumLines: precomputedMinimumLines ?? Self.minimumLines(in: blocks))
        case .plan(let plan, let blocks):
            // The card's padding and its title line.
            return ChatRowExtent(
                textBytes: plan.text.utf8.count, blocks: blocks.count, chrome: topSpacing + 56, inset: 24,
                minimumLines: precomputedMinimumLines ?? Self.minimumLines(in: blocks))
        case .user(let message):
            let chipChrome: CGFloat =
                (message.imageCount > 0 || !message.attachmentLabels.isEmpty) ? 22 : 0
            if message.command == nil {
                // The bubble's padding, and the room it leaves at the leading edge.
                return ChatRowExtent(
                    textBytes: precomputedUserDisplayedBytes
                        ?? ChatImageLink.displayedByteCount(of: message.text, imagePaths: message.imagePaths),
                    blocks: 1, chrome: topSpacing + 2 * density.bubbleVertical + chipChrome, inset: 48 + 2 * density.bubbleHorizontal,
                    minimumLines: precomputedMinimumLines ?? Self.explicitNewlineLines(in: message.text))
            } else {
                let text = message.displayText
                return ChatRowExtent(
                    textBytes: text.utf8.count, blocks: 1, chrome: topSpacing + 2 * density.bubbleVertical + chipChrome, inset: 48 + 2 * density.bubbleHorizontal,
                    minimumLines: precomputedMinimumLines ?? Self.explicitNewlineLines(in: text))
            }
        case .pending(let echo):
            let statusChrome: CGFloat = echo.state == .sent ? 0 : 22
            return ChatRowExtent(
                textBytes: echo.text.utf8.count, blocks: 1, chrome: topSpacing + 2 * density.bubbleVertical + statusChrome, inset: 48 + 2 * density.bubbleHorizontal,
                minimumLines: precomputedMinimumLines ?? Self.explicitNewlineLines(in: echo.text))
        case .tool(let tool):
            let inlineFileRows: Int
            if let changes = tool.fileChanges, !tool.showsDiffAsOutput {
                inlineFileRows = changes.soleNote != nil ? 1 : (changes.files.count + changes.notes.count)
            } else {
                inlineFileRows = 0
            }
            if tool.imagePath != nil {
                return ChatRowExtent(
                    textBytes: 0, blocks: 1, chrome: topSpacing + 186 + CGFloat(inlineFileRows) * 24)
            }
            if inlineFileRows > 0 {
                return ChatRowExtent(textBytes: 0, blocks: 1, chrome: topSpacing + 6 + CGFloat(inlineFileRows) * 24)
            }
            return nil
        case .questions(let questions) where !questions.isEmpty:
            let bytes = questions.reduce(0) { $0 + $1.text.utf8.count + ($1.answer?.utf8.count ?? 0) }
            return ChatRowExtent(
                textBytes: bytes, blocks: questions.count, chrome: topSpacing + CGFloat(questions.count) * 18)
        case .notice(let notice):
            if let command = notice.userCommandText {
                let detailChrome: CGFloat = (notice.detail?.isEmpty == false) ? 36 : 0
                return ChatRowExtent(
                    textBytes: command.utf8.count, blocks: 1, chrome: topSpacing + 20 + detailChrome, inset: 76)
            }
            if notice.isCollapsibleDetail {
                return nil
            }
            if (notice.detail?.isEmpty == false) || !notice.questions.isEmpty {
                let detailBytes = min(notice.detail?.utf8.count ?? 0, 360)
                let questionBytes = notice.questions.reduce(0) { $0 + $1.text.utf8.count }
                return ChatRowExtent(
                    textBytes: detailBytes + questionBytes,
                    blocks: max(1, 1 + notice.questions.count), chrome: topSpacing + 18, inset: 24)
            }
            return nil
        case .divider(let divider):
            if divider.kind == .compaction, let detail = divider.detail, !detail.isEmpty {
                return ChatRowExtent(textBytes: min(detail.utf8.count, 220), blocks: 1, chrome: topSpacing + 20)
            }
            return nil
        default:
            return nil
        }
    }

    static func computeMinimumLines(for content: Content) -> Int? {
        switch content {
        case .assistant(_, let blocks), .plan(_, let blocks):
            return minimumLines(in: blocks)
        case .user(let message):
            return explicitNewlineLines(in: message.command == nil ? message.text : message.displayText)
        case .pending(let echo):
            return explicitNewlineLines(in: echo.text)
        default:
            return nil
        }
    }

    static func computeUserDisplayedBytes(for content: Content, markedText: AttributedString?) -> Int? {
        guard case .user(let message) = content, message.command == nil else { return nil }
        if let markedText {
            return String(markedText.characters).utf8.count
        }
        return ChatImageLink.displayedByteCount(of: message.text, imagePaths: message.imagePaths)
    }

    private static func minimumLines(in blocks: [ChatMarkdownBlock]) -> Int {
        var sawHardStructure = false
        var total = 0
        for block in blocks {
            switch block.kind {
            case .code, .html:
                sawHardStructure = true
                total += 1 + block.text.utf8.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
            case .table:
                sawHardStructure = true
                total += max(1, (block.table?.rows.count ?? 1) * 2)
            case .thematicBreak:
                total += 1
            case .paragraph, .heading, .listItem:
                let breaks = block.text.utf8.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
                if breaks > 0 { sawHardStructure = true }
                total += 1 + breaks
            }
        }
        return sawHardStructure ? total : 0
    }

    private static func explicitNewlineLines(in text: String) -> Int {
        let breaks = text.utf8.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        return breaks >= 2 ? (1 + breaks) : 0
    }

    /// What the timeline lays out: a row placed differently is measured
    /// again, and a cell styled differently is configured again.
    var placement: ChatRowPlacement {
        ChatRowPlacement(
            topSpacing: topSpacing, isNested: isNested, isMuted: isMuted, followsToolRow: followsToolRow)
    }

    /// Whether the row holds controls besides its own disclosure, which
    /// VoiceOver must reach one by one rather than as one element: changed
    /// files to open, a diff with View All, or an image to open.
    var hasInnerControls: Bool {
        switch content {
        case .assistant:
            return !precomputedHTMLPaths.isEmpty
        case .tool(let tool):
            if tool.imagePath != nil { return true }
            guard let changes = tool.fileChanges else { return false }
            return tool.showsDiffAsOutput || !changes.files.isEmpty
        default:
            return false
        }
    }

    static func computeHTMLPaths(for content: Content) -> [String] {
        guard case .assistant(_, let blocks) = content else { return [] }
        return HostFileHTMLAssets.htmlLinks(in: blocks)
    }

    /// Whether a tap shows more of the row.
    var isExpandable: Bool {
        switch content {
        case .tool, .toolGroup: true
        case .reasoning(let reasoning): !reasoning.text.isEmpty
        case .turnHeader(let header): header.isFoldable
        case .notice(let notice): notice.isCollapsibleDetail
        default: false
        }
    }

    /// Whether the row is a message or command the user sent.
    var isUserMessage: Bool {
        switch content {
        case .user, .pending:
            true
        case .notice(let notice):
            notice.userCommandText != nil
        default:
            false
        }
    }

    var imagePath: String? {
        guard case .tool(let tool) = content else { return nil }
        return tool.imagePath
    }

    /// The image files the row's message names by path or carried, each path
    /// once in reading order, with any numbered display title (`ChatImageLink`).
    var messageImages: [ChatImageLink.Reference] {
        if let precomputedMessageImages { return precomputedMessageImages }
        return Self.computeMessageImages(for: content, markedText: precomputedMarkedText)
    }

    static func computeMarkedText(for content: Content) -> AttributedString? {
        switch content {
        case .user(let message):
            if let command = message.command {
                return command.arguments.isEmpty
                    ? AttributedString()
                    : ChatImageLink.marking(command.arguments, imagePaths: message.imagePaths)
            }
            return ChatImageLink.marking(message.text, imagePaths: message.imagePaths)
        case .pending(let echo):
            return ChatImageLink.marking(echo.text, stagedImagePaths: echo.stagedImagePaths)
        default:
            return nil
        }
    }

    static func computeMessageImages(
        for content: Content, markedText: AttributedString? = nil
    ) -> [ChatImageLink.Reference] {
        switch content {
        case .user(let message):
            let sourceText = message.command?.arguments ?? message.text
            let linked: [ChatImageLink.Reference]
            if sourceText.isEmpty {
                linked = []
            } else if let markedText {
                linked = ChatImageLink.references(in: markedText)
            } else {
                linked = ChatImageLink.references(
                    in: ChatImageLink.marking(sourceText, imagePaths: message.imagePaths))
            }
            var seen = Set(linked.map(\.path))
            var nextImageNumber = linked.filter { $0.mediaKind == .image }.count + 1
            var nextVideoNumber = linked.filter { $0.mediaKind == .video }.count + 1
            var extras: [ChatImageLink.Reference] = []
            for path in message.imagePaths where seen.insert(path).inserted {
                let title: String?
                if ChatImageLink.isStagedVideoPath(path) {
                    title = ChatImageLink.stagedVideoLabel(number: nextVideoNumber)
                    nextVideoNumber += 1
                } else if ChatImageLink.isStagedImagePath(path) {
                    title = ChatImageLink.stagedImageLabel(number: nextImageNumber)
                    nextImageNumber += 1
                } else {
                    title = nil
                }
                extras.append(ChatImageLink.Reference(path: path, title: title))
            }
            return linked + extras
        case .pending(let echo):
            let marked = markedText ?? ChatImageLink.marking(echo.text, stagedImagePaths: echo.stagedImagePaths)
            return ChatImageLink.references(in: marked)
        case .assistant(_, let blocks), .plan(_, let blocks):
            guard blocks.contains(where: { $0.hasImageLinks || $0.table?.hasImageLinks == true }) else {
                return []
            }
            var seen: Set<String> = []
            var results: [ChatImageLink.Reference] = []
            for block in blocks {
                if block.hasImageLinks {
                    for ref in ChatImageLink.references(in: block.content) where seen.insert(ref.path).inserted {
                        results.append(ref)
                    }
                }
                if let table = block.table, table.hasImageLinks {
                    for tableRow in table.rows {
                        for cell in tableRow {
                            for ref in ChatImageLink.references(in: cell) where seen.insert(ref.path).inserted {
                                results.append(ref)
                            }
                        }
                    }
                }
            }
            return results
        default:
            return []
        }
    }

    static func computeInlineDiffs(for content: Content) -> [String: ChatFileDiff] {
        guard case .tool(let tool) = content, let changes = tool.fileChanges, !changes.files.isEmpty else {
            return [:]
        }
        var diffs: [String: ChatFileDiff] = [:]
        diffs.reserveCapacity(changes.files.count)
        for file in changes.files where file.lineCount > 0 && !file.hunks.isEmpty {
            diffs[file.path] = ChatFileDiff(file.keeping(ChatFileChanges.rowLimits))
        }
        return diffs
    }

    /// The image files the row's message names by path or carried, as
    /// written and each once (`ChatImageLink`).
    var messageImagePaths: [String] {
        messageImages.map(\.path)
    }

    /// What Copy and Select Text take: the whole message as written, the
    /// Markdown source for the model's text. Nil for rows without text.
    var copyText: String? {
        let text: String? =
            switch content {
            case .user(let message): message.displayText
            case .assistant(let source, _): source
            case .reasoning(let reasoning): reasoning.text
            case .tool(let tool):
                if let activity = tool.subagentActivity {
                    ChatSubagentPresentation(activity: activity).copyText
                } else {
                    [tool.title, tool.subtitle, tool.preview?.text, tool.fileChanges?.copyText]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
                }
            case .plan(let plan, _): plan.text
            case .questions(let questions): questions.map(\.text).joined(separator: "\n\n")
            case .notice(let notice):
                [notice.title, notice.rawDetail ?? notice.detail].compactMap { $0 }.joined(separator: "\n")
            case .pending(let echo): echo.text
            case .toolGroup(let group): group.summary
            case .divider, .olderHistory, .turnHeader: nil
            }
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}

struct ChatRowPlacement: Hashable, Sendable {
    var topSpacing: CGFloat
    var isNested: Bool
    var isMuted: Bool
    var followsToolRow: ChatToolRowKind?
}

/// What a tool row is, by the height it draws: a tap target, or a plain line.
enum ChatToolRowKind: Hashable, Sendable {
    case actionable
    case passive
}

/// The header of a turn: how long the running turn has worked, or the
/// fold over a finished turn's steps above its final answer.
struct ChatTurnHeader: Hashable, Sendable {
    enum State: Hashable, Sendable {
        /// The turn runs; the header counts up from its start.
        case working(since: Date)
        /// The turn finished; nil when its records give no duration.
        case worked(TimeInterval?)
    }

    var state: State
    var isOpen: Bool
    /// The rows the fold holds.
    var stepCount: Int
    /// While the turn runs: what it does now, as its newest running call or
    /// the to-do it is on says.
    var liveStep: String?
    /// While the turn runs: how far through its to-do list it is.
    var todoProgress: ChatTodoProgress?

    var isFoldable: Bool {
        if case .worked = state { true } else { false }
    }

    /// "Working for 0:58 · Inspecting the build · 1/5": the clock, then what
    /// the turn does now and its to-do progress, when it has either.
    func workingLine(elapsed: String) -> String {
        var parts = [String(localized: "Working for \(elapsed)")]
        if let liveStep, !liveStep.isEmpty { parts.append(liveStep) }
        if let todoProgress { parts.append("\(todoProgress.done)/\(todoProgress.total)") }
        return parts.joined(separator: " · ")
    }

    /// What VoiceOver adds to "Working": the step and the to-do progress.
    var spokenDetail: String? {
        var parts: [String] = []
        if let liveStep, !liveStep.isEmpty { parts.append(liveStep) }
        if let todoProgress {
            parts.append(String(localized: "\(todoProgress.done) of \(todoProgress.total) tasks done"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// Tasks done of the tasks a turn listed.
struct ChatTodoProgress: Hashable, Sendable {
    var done: Int
    var total: Int
}

/// Consecutive tool calls shown as one summary row (ADR 0024).
struct ChatToolGroup: Hashable, Sendable {
    /// "Ran 2 commands, Edited 2 files".
    var summary: String
    /// The first call's kind, whose symbol the header shows.
    var kind: ChatToolActivity.Kind
    /// Lines added and removed across the calls, nil when none recorded any.
    var added: Int?
    var removed: Int?
    /// Calls that failed, were declined, interrupted or not completed.
    var failed: Int
    var isRunning: Bool
    var calls: Int
    var isOpen: Bool
}

/// What decides how a turn shows: whether the newest one still runs, and
/// whether finished ones fold.
struct ChatTurnSignals: Equatable, Sendable {
    var activity: ChatAgentActivity
    /// Background Work still runs, which keeps the newest turn open.
    var isBackgroundWorkRunning: Bool
    /// The Fold Finished Turns setting.
    var foldsFinishedTurns: Bool
    /// The Host is connected and the rows come from it, not only from the
    /// device. Otherwise they read as last seen: no turn runs, and no call
    /// spins.
    var isLive: Bool
    /// Earlier messages load only when the user asks
    /// (`ChatConversationSnapshot.olderAwaitsUser`), so the turn whose start
    /// they hold reads as finished as far as it is loaded.
    var olderAwaitsUser: Bool

    init(
        activity: ChatAgentActivity = .unknown, isBackgroundWorkRunning: Bool = false, foldsFinishedTurns: Bool = true,
        isLive: Bool = true, olderAwaitsUser: Bool = false
    ) {
        self.activity = activity
        self.isBackgroundWorkRunning = isBackgroundWorkRunning
        self.foldsFinishedTurns = foldsFinishedTurns
        self.isLive = isLive
        self.olderAwaitsUser = olderAwaitsUser
    }

    /// Whether something live backs the rows: the Host is connected and the
    /// conversation came from it on this visit. A failed read alone keeps
    /// them live, so one missed poll doesn't flicker them.
    static func isLive(hostStatus: EventsSessionStatus?, conversation: ChatConversationSnapshot) -> Bool {
        hostStatus == .connected && !conversation.isFromCache
    }
}

/// What the timeline shows. `generation` changes when the conversation does,
/// which reloads the list at its end instead of diffing into it.
struct ChatTimelineState: Sendable {
    var generation: Int
    /// Bumped on every change, so an unchanged state applies as nothing.
    var revision: Int
    /// One row per entry and pending message, before any fold.
    var rows: [ChatRow]
    /// True once the first content (saved or read from the Host) is in.
    var isReady: Bool
    /// The turns the transcript records, oldest first.
    var turns: [ChatTurn] = []
    /// How the turn the rows open inside ended, when they record it.
    var precedingTurnEnd: ChatTurnEnd?
    var signals = ChatTurnSignals()

    static let empty = ChatTimelineState(generation: 0, revision: 0, rows: [], isReady: false)
}
