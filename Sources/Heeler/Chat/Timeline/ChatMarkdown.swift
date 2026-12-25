import Foundation
import os
import SwiftUI

/// Script elevation for inline and display LaTeX math rendered in Chat.
enum ChatMathScript: Int, Codable, Hashable, Sendable {
    case superscript = 1
    case subscriptLevel = -1
}

/// Custom `AttributedString` attribute marking superscript and subscript runs
/// produced by `ChatMathRenderer`.
enum ChatMathScriptAttribute: AttributedStringKey {
    typealias Value = ChatMathScript
    static let name = "HeelerChatMathScript"
}

extension AttributeScopes {
    struct HeelerChatMathAttributes: AttributeScope {
        let mathScript: ChatMathScriptAttribute
    }
}

/// One block of an assistant message's Markdown, in reading order: a
/// paragraph, a heading, a list item, a code block and so on.
///
/// SwiftUI's `Text` draws inline styles and links but ignores block
/// structure, and Foundation's parser puts no newlines between blocks, so a
/// whole message in one `Text` runs its headings, paragraphs and list items
/// together. Chat draws one of these at a time instead and lays out lists,
/// quotes and code itself.
struct ChatMarkdownBlock: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case paragraph
        /// Levels 1 through 6.
        case heading(level: Int)
        /// The first block of a list item, drawn after its marker: a bullet
        /// that changes with depth, or the item's number, counting up from
        /// the list's first number as Markdown renderers do (`1.` `1.` `1.`
        /// shows as 1, 2, 3). A GFM task's box takes its bullet's place
        /// (`openTask`, `doneTask`).
        case listItem(marker: String)
        /// A fenced or indented code block. The language is the first word
        /// of the fence's info string.
        case code(language: String?)
        /// A GFM table, with source retained for selection and structured
        /// cells for native column layout.
        case table
        case thematicBreak
        /// A raw HTML block, shown as written. Chat never interprets HTML.
        case html
    }

    struct Table: Sendable, Equatable {
        enum Alignment: Sendable { case left, center, right }
        var columns: [Alignment]
        /// Header first, then body rows. Empty cells retain their positions.
        var rows: [[AttributedString]]
        let hasImageLinks: Bool
        let hasFileLinks: Bool
        let hasWebLinks: Bool

        var hasAnyLinks: Bool { hasImageLinks || hasFileLinks || hasWebLinks }

        init(columns: [Alignment], rows: [[AttributedString]]) {
            self.columns = columns
            self.rows = rows
            var sawImage = false
            var sawFile = false
            var sawWeb = false
            for row in rows where !sawImage || !sawFile || !sawWeb {
                for cell in row where !sawImage || !sawFile || !sawWeb {
                    for run in cell.runs {
                        if !sawImage, run[ChatImageLink.PathAttribute.self] != nil {
                            sawImage = true
                        }
                        if !sawFile, run[ChatFileLink.self] != nil {
                            sawFile = true
                        }
                        if !sawWeb, run.link != nil {
                            sawWeb = true
                        }
                        if sawImage && sawFile && sawWeb { break }
                    }
                }
            }
            self.hasImageLinks = sawImage
            self.hasFileLinks = sawFile
            self.hasWebLinks = sawWeb
        }

        static func == (lhs: Table, rhs: Table) -> Bool {
            lhs.columns == rhs.columns && lhs.rows == rhs.rows
        }
    }

    /// The markers of a bulleted item written `- [ ]` and `- [x]`, whose
    /// box Foundation's parser leaves as text.
    static let openTask = "☐"
    static let doneTask = "☑"

    private static let renderIDCounter = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    private static func nextRenderID() -> UInt64 {
        renderIDCounter.withLock { value in
            value &+= 1
            return value
        }
    }

    let renderID: UInt64
    let table: Table?
    let kind: Kind
    /// What to draw: the text with its inline styles (emphasis, strong,
    /// inline code, strikethrough) and permitted links, and without block
    /// attributes. Empty for a thematic break, and for a list item whose
    /// first block is not a paragraph; that block follows as its own. A code
    /// block's is its text, with each line that is an image's path marked
    /// (`ChatImageLink.markingLines`).
    let content: AttributedString
    let hasImageLinks: Bool
    let hasFileLinks: Bool
    let hasStrongOrCode: Bool
    let hasAnyInlineIntent: Bool
    let hasAnyLinks: Bool
    /// The block as plain text, for Select Text and VoiceOver. A list item
    /// starts with its marker and a space, so a numbered list keeps its
    /// numbers when it is selected or read aloud. Empty for a thematic break.
    let text: String
    /// How many list items contain the block: 0 outside any list, 1 in a
    /// top-level item.
    let listDepth: Int
    /// How many block quotes contain the block.
    let quoteDepth: Int
    /// Whether Claude Code's terminal shows a blank line between this block
    /// and the one before (see `ChatMarkdown`); otherwise it starts on the
    /// next line. Always false for the first block.
    let blankLineBefore: Bool
    /// Whether this paragraph holds a standalone display math formula
    /// (`$$...$$` or `\[...\]`) that should render centered as a block.
    let isDisplayMath: Bool

    init(
        kind: Kind, content: AttributedString, text: String, listDepth: Int = 0, quoteDepth: Int = 0,
        blankLineBefore: Bool = false, table: Table? = nil, isDisplayMath: Bool = false
    ) {
        self.renderID = Self.nextRenderID()
        self.table = table
        self.kind = kind
        self.content = content
        var sawImage = false
        var sawFile = false
        var sawStrongOrCode = false
        var sawAnyInlineIntent = false
        var sawWebLink = false
        for run in content.runs {
            if !sawImage, run[ChatImageLink.PathAttribute.self] != nil { sawImage = true }
            if !sawFile, run[ChatFileLink.self] != nil { sawFile = true }
            if !sawWebLink, run.link != nil { sawWebLink = true }
            if !sawAnyInlineIntent, run[ChatMathScriptAttribute.self] != nil {
                sawAnyInlineIntent = true
            }
            if let intent = run.inlinePresentationIntent, !intent.isEmpty {
                sawAnyInlineIntent = true
                if !sawStrongOrCode,
                    intent.contains(.stronglyEmphasized) || intent.contains(.code)
                {
                    sawStrongOrCode = true
                }
            }
            if sawImage && sawFile && sawStrongOrCode && sawAnyInlineIntent && sawWebLink { break }
        }
        self.hasImageLinks = sawImage
        self.hasFileLinks = sawFile
        self.hasStrongOrCode = sawStrongOrCode
        self.hasAnyInlineIntent = sawAnyInlineIntent
        self.hasAnyLinks = sawImage || sawFile || sawWebLink || (table?.hasAnyLinks ?? false)
        self.text = text
        self.listDepth = listDepth
        self.quoteDepth = quoteDepth
        self.blankLineBefore = blankLineBefore
        self.isDisplayMath = isDisplayMath
    }

    func withBlankLineBefore(_ blankLineBefore: Bool) -> ChatMarkdownBlock {
        guard self.blankLineBefore != blankLineBefore else { return self }
        return ChatMarkdownBlock(
            kind: kind,
            content: content,
            text: text,
            listDepth: listDepth,
            quoteDepth: quoteDepth,
            blankLineBefore: blankLineBefore,
            table: table,
            isDisplayMath: isDisplayMath)
    }

    static func == (lhs: ChatMarkdownBlock, rhs: ChatMarkdownBlock) -> Bool {
        lhs.table == rhs.table
            && lhs.kind == rhs.kind
            && lhs.content == rhs.content
            && lhs.text == rhs.text
            && lhs.listDepth == rhs.listDepth
            && lhs.quoteDepth == rhs.quoteDepth
            && lhs.blankLineBefore == rhs.blankLineBefore
            && lhs.isDisplayMath == rhs.isDisplayMath
    }
}

/// Splits an assistant message's Markdown into blocks.
///
/// Foundation's parser (`AttributedString(markdown:)` with the full GFM
/// syntax) reports structure only through each run's `presentationIntent`.
/// Runs are grouped by their innermost block; list and quote depths come
/// from the intents that enclose it. Nothing is fetched or interpreted:
/// images keep only their alt text, HTML stays text, and links that fail
/// `ChatLinkPolicy` keep their text but stop being links. Paths to image
/// files on the Host are marked for Chat to open on a tap (`ChatImageLink`).
///
/// Lines follow Claude Code's terminal, which keeps the source's: a single
/// line break stays a line break, and blocks are a blank line apart only
/// where the source has one or more blank lines between them. On top of
/// that, a heading is followed by a blank line (in a top-level list, only
/// before the rest of its item and the items after it), and a table or
/// quote at the top level has one around it. A table inside a quote has
/// one below it before the rest of the quote; one in a list item has one
/// below it before the next item and none before the rest of its item.
/// List items stay together unless at least two blank lines part them.
/// Codex's terminal spaces blocks differently in several ways, among them a
/// blank line between every two top-level blocks; Chat follows Claude
/// Code's for every Agent.
///
/// Parsing is pure and safe off the main actor; callers memoize the result
/// per entry revision.
enum ChatMarkdown {
    /// Larger sources show as one plain paragraph, as written. Parse time
    /// grows with inline markup (a dense 48 KB paragraph took about 0.1 s on
    /// an M-series Mac, and phones are slower).
    static let maximumSourceBytes = 48 * 1_024

    /// Cached settled top-level prefix for incremental streaming Markdown parses.
    /// Everything in `settledSource` ends at a clean top-level `\n\n` boundary
    /// outside fenced code blocks, lists, quotes, tables, HTML blocks, and
    /// reference definitions, so appending streaming text never alters
    /// `settledBlocks`.
    struct IncrementalState: Sendable {
        let settledSource: String
        let settledBlocks: [ChatMarkdownBlock]
        let blankLineBeforeTail: Bool
        let usedUnclosedFenceFastPath: Bool

        init(
            settledSource: String,
            settledBlocks: [ChatMarkdownBlock],
            blankLineBeforeTail: Bool = true,
            usedUnclosedFenceFastPath: Bool = false
        ) {
            self.settledSource = settledSource
            self.settledBlocks = settledBlocks
            self.blankLineBeforeTail = blankLineBeforeTail
            self.usedUnclosedFenceFastPath = usedUnclosedFenceFastPath
        }
    }

    static let minimumIncrementalSourceBytes = 512

    /// Parses `source` incrementally when `source` extends a previously cached
    /// settled top-level prefix, avoiding full-document re-parsing on every
    /// streaming edit while producing blocks identical to `blocks(from: source)`.
    static func blocksIncremental(
        from source: String,
        previousState: IncrementalState?
    ) -> (blocks: [ChatMarkdownBlock], state: IncrementalState?) {
        if source.allSatisfy(\.isWhitespace) { return ([], nil) }
        guard source.utf8.count <= maximumSourceBytes else {
            return ([plainParagraph(source)], nil)
        }
        guard source.utf8.count >= minimumIncrementalSourceBytes,
            !source.utf8.contains(UInt8(ascii: "\r")),
            !hasReferenceOrFootnoteSyntax(source)
        else {
            return (blocks(from: source), nil)
        }

        // Reuse already-settled prefix when `source` still starts with it.
        if let previousState,
            source.utf8.count > previousState.settledSource.utf8.count,
            source.hasPrefix(previousState.settledSource)
        {
            let suffixStart = source.utf8.index(
                source.utf8.startIndex, offsetBy: previousState.settledSource.utf8.count)
            let suffix = String(source[suffixStart...])
            if let splitOffset = lastSafeTopLevelSplitUTF8Offset(in: suffix) {
                let midEnd = suffix.utf8.index(suffix.utf8.startIndex, offsetBy: splitOffset)
                let midSource = String(suffix[..<midEnd])
                let tailSource = String(suffix[midEnd...])
                var midBlocks = blocks(from: midSource)
                let (tailBlocks, usedFastPath) = blocksOrUnclosedCodeFastPath(from: tailSource)
                var adjustedTail = tailBlocks
                if !midBlocks.isEmpty, !adjustedTail.isEmpty {
                    if !previousState.settledBlocks.isEmpty {
                        midBlocks[0] = midBlocks[0].withBlankLineBefore(previousState.blankLineBeforeTail)
                    }
                    adjustedTail[0] = adjustedTail[0].withBlankLineBefore(true)
                    let newSettledBlocks = previousState.settledBlocks + midBlocks
                    let newSettledSource = previousState.settledSource + midSource
                    return (
                        newSettledBlocks + adjustedTail,
                        IncrementalState(
                            settledSource: newSettledSource,
                            settledBlocks: newSettledBlocks,
                            blankLineBeforeTail: true,
                            usedUnclosedFenceFastPath: usedFastPath)
                    )
                }
            }
            if let split = splitParagraphBeforeUnclosedFence(
                in: suffix,
                settledSource: previousState.settledSource,
                settledBlocks: previousState.settledBlocks,
                blankLineBeforePrefix: previousState.blankLineBeforeTail)
            {
                return split
            }
            let (rawTailBlocks, usedFastPath) = blocksOrUnclosedCodeFastPath(from: suffix)
            var tailBlocks = rawTailBlocks
            if !tailBlocks.isEmpty {
                if !previousState.settledBlocks.isEmpty {
                    tailBlocks[0] = tailBlocks[0].withBlankLineBefore(previousState.blankLineBeforeTail)
                }
                let nextState = IncrementalState(
                    settledSource: previousState.settledSource,
                    settledBlocks: previousState.settledBlocks,
                    blankLineBeforeTail: previousState.blankLineBeforeTail,
                    usedUnclosedFenceFastPath: usedFastPath)
                return (previousState.settledBlocks + tailBlocks, nextState)
            }
            return (blocks(from: source), nil)
        }

        // Cold seed: split at the last safe top-level boundary if one exists.
        if let splitOffset = lastSafeTopLevelSplitUTF8Offset(in: source) {
            let splitIndex = source.utf8.index(source.utf8.startIndex, offsetBy: splitOffset)
            let prefixSource = String(source[..<splitIndex])
            let tailSource = String(source[splitIndex...])
            let prefixBlocks = blocks(from: prefixSource)
            let (rawTailBlocks, usedFastPath) = blocksOrUnclosedCodeFastPath(from: tailSource)
            var tailBlocks = rawTailBlocks
            if !prefixBlocks.isEmpty, !tailBlocks.isEmpty {
                tailBlocks[0] = tailBlocks[0].withBlankLineBefore(true)
                return (
                    prefixBlocks + tailBlocks,
                    IncrementalState(
                        settledSource: prefixSource,
                        settledBlocks: prefixBlocks,
                        blankLineBeforeTail: true,
                        usedUnclosedFenceFastPath: usedFastPath)
                )
            }
        }
        if let split = splitParagraphBeforeUnclosedFence(
            in: source, settledSource: "", settledBlocks: [], blankLineBeforePrefix: false)
        {
            return split
        }
        let (result, usedFastPath) = blocksOrUnclosedCodeFastPath(from: source)
        let state = usedFastPath
            ? IncrementalState(settledSource: "", settledBlocks: [], blankLineBeforeTail: false, usedUnclosedFenceFastPath: true)
            : nil
        return (result, state)
    }

    private static func blocksOrUnclosedCodeFastPath(
        from source: String
    ) -> (blocks: [ChatMarkdownBlock], usedFastPath: Bool) {
        if let fastBlock = fastPathUnclosedFencedCodeBlock(from: source) {
            return ([fastBlock], true)
        }
        return (blocks(from: source), false)
    }

    /// Handles an unambiguous single-`\n` transition from a top-level paragraph into
    /// a trailing unclosed fenced code block, settling the paragraph once so later
    /// streaming tokens inside the fence bypass `AttributedString(markdown:)`.
    private static func splitParagraphBeforeUnclosedFence(
        in source: String,
        settledSource: String,
        settledBlocks: [ChatMarkdownBlock],
        blankLineBeforePrefix: Bool
    ) -> (blocks: [ChatMarkdownBlock], state: IncrementalState)? {
        guard let splitOffset = singleNewlineUnclosedFenceSplitUTF8Offset(in: source) else {
            return nil
        }
        let splitIndex = source.utf8.index(source.utf8.startIndex, offsetBy: splitOffset)
        let prefixSource = String(source[..<splitIndex])
        let tailSource = String(source[splitIndex...])
        guard let codeBlock = fastPathUnclosedFencedCodeBlock(from: tailSource) else {
            return nil
        }
        var prefixBlocks = blocks(from: prefixSource)
        guard let lastPrefix = prefixBlocks.last,
            lastPrefix.kind == .paragraph,
            lastPrefix.listDepth == 0,
            lastPrefix.quoteDepth == 0
        else {
            return nil
        }
        if !settledBlocks.isEmpty {
            prefixBlocks[0] = prefixBlocks[0].withBlankLineBefore(blankLineBeforePrefix)
        }
        let newSettledBlocks = settledBlocks + prefixBlocks
        let newSettledSource = settledSource + prefixSource
        let state = IncrementalState(
            settledSource: newSettledSource,
            settledBlocks: newSettledBlocks,
            blankLineBeforeTail: false,
            usedUnclosedFenceFastPath: true)
        return (newSettledBlocks + [codeBlock], state)
    }

    /// Finds the UTF-8 start offset of a trailing top-level unclosed fence that
    /// interrupts a paragraph after a single `\n` (not already split by `\n\n`).
    private static func singleNewlineUnclosedFenceSplitUTF8Offset(in source: String) -> Int? {
        let bytes = Array(source.utf8)
        let n = bytes.count
        var pos = 0
        var activeFence: (char: UInt8, count: Int)? = nil
        var activeDisplayMath: UInt8? = nil
        var fenceStartOffset: Int? = nil

        while pos < n {
            let lineStart = pos
            while pos < n, bytes[pos] != 0x0A { pos += 1 }
            let lineEnd = pos
            let nextStart = pos < n ? pos + 1 : n
            let slice = bytes[lineStart..<lineEnd]

            if let fence = activeFence {
                let content = slice.drop(while: { $0 == 0x20 })
                let run = content.prefix(while: { $0 == fence.char }).count
                if slice.count - content.count <= 3, run >= fence.count,
                   content.dropFirst(run).allSatisfy({ $0 == 0x20 || $0 == 0x09 })
                {
                    activeFence = nil
                    fenceStartOffset = nil
                }
                pos = nextStart
                continue
            }

            let trimmed = slice.drop(while: { $0 == 0x20 || $0 == 0x09 })
            let trimmedEnd = trimmed.reversed().drop(while: { $0 == 0x20 || $0 == 0x09 })
            let trimmedCount = trimmedEnd.count
            if let mathDelim = activeDisplayMath {
                if trimmedCount == 2 {
                    let first = trimmed[trimmed.startIndex]
                    let second = trimmed[trimmed.index(after: trimmed.startIndex)]
                    if (mathDelim == 0x24 && first == 0x24 && second == 0x24)
                        || (mathDelim == 0x5B && first == 0x5C && second == 0x5D)
                    {
                        activeDisplayMath = nil
                    }
                }
                pos = nextStart
                continue
            }

            if trimmedCount == 2 {
                let first = trimmed[trimmed.startIndex]
                let second = trimmed[trimmed.index(after: trimmed.startIndex)]
                if first == 0x24 && second == 0x24 {
                    activeDisplayMath = 0x24
                    pos = nextStart
                    continue
                }
                if first == 0x5C && second == 0x5B {
                    activeDisplayMath = 0x5B
                    pos = nextStart
                    continue
                }
            }

            if let first = slice.first, first == 0x60 || first == 0x7E {
                let run = slice.prefix(while: { $0 == first }).count
                if run >= 3, lineStart > 0 {
                    activeFence = (first, run)
                    fenceStartOffset = lineStart
                }
            }
            pos = nextStart
        }

        return activeFence != nil ? fenceStartOffset : nil
    }

    /// Fast-paths a trailing unclosed top-level fenced code block (` ``` ` or `~~~`)
    /// without invoking `AttributedString(markdown:)`, falling back on any ambiguous fence.
    static func fastPathUnclosedFencedCodeBlock(from source: String) -> ChatMarkdownBlock? {
        let utf8 = source.utf8
        guard let firstByte = utf8.first, firstByte == 0x60 || firstByte == 0x7E else {
            return nil
        }
        var cursor = utf8.startIndex
        var fenceCount = 0
        while cursor < utf8.endIndex, utf8[cursor] == firstByte {
            fenceCount += 1
            cursor = utf8.index(after: cursor)
        }
        guard fenceCount >= 3 else { return nil }

        let infoStart = cursor
        while cursor < utf8.endIndex, utf8[cursor] != 0x0A {
            let b = utf8[cursor]
            if (firstByte == 0x60 && b == 0x60) || b == 0x5C || b == 0x26 || b == 0x00 {
                return nil
            }
            cursor = utf8.index(after: cursor)
        }
        guard cursor < utf8.endIndex else { return nil }
        let infoSlice = source[infoStart..<cursor]
        let bodyStart = utf8.index(after: cursor)
        guard bodyStart < utf8.endIndex else { return nil }
        let body = source[bodyStart...]
        guard !body.hasPrefix("\u{FEFF}") else { return nil }

        guard !utf8[bodyStart...].contains(0) else { return nil }
        for line in utf8[bodyStart...].split(separator: 0x0A) {
            let content = line.drop(while: { $0 == 0x20 })
            let run = content.prefix(while: { $0 == firstByte }).count
            if line.count - content.count <= 3, run >= fenceCount,
               content.dropFirst(run).allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { return nil }
        }

        let language = infoSlice.split(whereSeparator: \.isWhitespace).first.map(String.init)
        let text = body.hasSuffix("\n") ? String(body.dropLast()) : String(body)
        return ChatMarkdownBlock(
            kind: .code(language: language),
            content: ChatImageLink.markingLines(text),
            text: text,
            listDepth: 0,
            quoteDepth: 0,
            blankLineBefore: false)
    }

    /// Reference link definitions (`[id]: url`) and footnotes (`[^id]`) can
    /// retroactively change how earlier paragraphs parse, so disable incremental
    /// splitting whenever either marker appears anywhere in the message.
    private static func hasReferenceOrFootnoteSyntax(_ source: String) -> Bool {
        let bytes = Array(source.utf8)
        let n = bytes.count
        var i = 0
        while i + 1 < n {
            let b = bytes[i]
            if b == 0x5D, bytes[i + 1] == 0x3A { // "]:"
                return true
            }
            if b == 0x5B, bytes[i + 1] == 0x5E { // "[^"
                return true
            }
            i += 1
        }
        return false
    }

    /// Finds the last UTF-8 offset right after a top-level `\n\n` where the
    /// preceding block is safely closed and the following text starts a fresh
    /// independent top-level block (paragraph, ATX heading, or fenced code).
    private static func lastSafeTopLevelSplitUTF8Offset(in source: String) -> Int? {
        let bytes = Array(source.utf8)
        let n = bytes.count
        guard n >= 4 else { return nil }

        struct LineSpan {
            let start: Int
            let end: Int // exclusive of '\n'
            let nextStart: Int // index right after '\n' (or n)
        }

        var lines: [LineSpan] = []
        lines.reserveCapacity(max(8, n / 48))
        var pos = 0
        while pos < n {
            let lineStart = pos
            while pos < n, bytes[pos] != 0x0A { pos += 1 }
            let lineEnd = pos
            let nextStart = pos < n ? pos + 1 : n
            lines.append(LineSpan(start: lineStart, end: lineEnd, nextStart: nextStart))
            pos = nextStart
        }
        guard lines.count >= 3 else { return nil }

        func isBlank(_ span: LineSpan) -> Bool {
            var i = span.start
            while i < span.end {
                let b = bytes[i]
                if b != 0x20 && b != 0x09 { return false }
                i += 1
            }
            return true
        }

        func leadingSpaces(_ span: LineSpan) -> (spaces: Int, firstNonSpace: Int) {
            var i = span.start
            var spaces = 0
            while i < span.end {
                let b = bytes[i]
                if b == 0x20 {
                    spaces += 1
                    i += 1
                } else if b == 0x09 {
                    spaces += 4
                    i += 1
                } else {
                    break
                }
            }
            return (spaces, i)
        }

        func fenceDelimiter(_ span: LineSpan) -> (char: UInt8, count: Int)? {
            let (spaces, idx) = leadingSpaces(span)
            guard spaces <= 3, idx < span.end else { return nil }
            let ch = bytes[idx]
            guard ch == 0x60 || ch == 0x7E else { return nil } // ` or ~
            var j = idx
            while j < span.end, bytes[j] == ch { j += 1 }
            let count = j - idx
            guard count >= 3 else { return nil }
            return (ch, count)
        }

        func isUnsafeNeighborLine(_ span: LineSpan) -> Bool {
            let (spaces, idx) = leadingSpaces(span)
            guard idx < span.end else { return true }
            if spaces > 0 { return true }
            let b = bytes[idx]
            // Blockquote, HTML, table pipe, thematic/setext markers, list bullets
            if b == 0x3E || b == 0x3C || b == 0x7C || b == 0x3D || b == 0x2D || b == 0x2A || b == 0x2B || b == 0x5F {
                return true
            }
            // Ordered list marker ("1. " or "1) ")
            if b >= 0x30 && b <= 0x39 {
                var j = idx
                while j < span.end, bytes[j] >= 0x30 && bytes[j] <= 0x39 { j += 1 }
                if j < span.end, bytes[j] == 0x2E || bytes[j] == 0x29 {
                    return true
                }
            }
            // Table separator / pipe anywhere on line
            var k = idx
            while k < span.end {
                if bytes[k] == 0x7C { return true }
                k += 1
            }
            return false
        }

        // Track fenced code blocks and multi-line display math blocks and only
        // accept split points strictly outside both, immediately after one or
        // more blank lines, where the preceding non-blank line was a safe
        // top-level line (or closing fence) and the next non-blank line starts
        // a safe top-level paragraph/heading.
        var activeFence: (char: UInt8, count: Int)? = nil
        var activeDisplayMath: UInt8? = nil // 0x24 for $$, 0x5B for \[
        var prevNonBlankLineIndex: Int? = nil
        var prevNonBlankWasClosingFence = false
        var bestSplitOffset: Int? = nil

        func trimmedLineMatches(_ span: LineSpan, _ a: UInt8, _ b: UInt8) -> Bool {
            var i = span.start
            while i < span.end, bytes[i] == 0x20 || bytes[i] == 0x09 { i += 1 }
            var j = span.end
            while j > i, bytes[j - 1] == 0x20 || bytes[j - 1] == 0x09 { j -= 1 }
            return j - i == 2 && bytes[i] == a && bytes[i + 1] == b
        }

        for idx in 0..<lines.count {
            let span = lines[idx]
            if let fence = activeFence {
                if let closing = fenceDelimiter(span), closing.char == fence.char, closing.count >= fence.count {
                    // Verify nothing but spaces/tabs after closing fence.
                    let (_, first) = leadingSpaces(span)
                    var j = first + closing.count
                    var onlyTrailingSpace = true
                    while j < span.end {
                        if bytes[j] != 0x20 && bytes[j] != 0x09 {
                            onlyTrailingSpace = false
                            break
                        }
                        j += 1
                    }
                    if onlyTrailingSpace {
                        activeFence = nil
                        prevNonBlankLineIndex = idx
                        prevNonBlankWasClosingFence = true
                        continue
                    }
                }
                continue
            }

            if let mathDelim = activeDisplayMath {
                let closes: Bool = (mathDelim == 0x24 && trimmedLineMatches(span, 0x24, 0x24))
                    || (mathDelim == 0x5B && trimmedLineMatches(span, 0x5C, 0x5D))
                if closes {
                    activeDisplayMath = nil
                    prevNonBlankLineIndex = idx
                    prevNonBlankWasClosingFence = true
                }
                continue
            }

            if isBlank(span) {
                continue
            }

            // Check if there was at least one blank line directly before `idx`,
            // meaning `lines[idx - 1]` is blank and we have seen prior content.
            if idx > 0, isBlank(lines[idx - 1]), let prevIdx = prevNonBlankLineIndex {
                let prevSafe = prevNonBlankWasClosingFence || !isUnsafeNeighborLine(lines[prevIdx])
                let nextIsFence = fenceDelimiter(span) != nil
                let nextSafe = nextIsFence || !isUnsafeNeighborLine(span)
                // Also verify the line after `idx` is not a setext underline (`---` / `===`)
                // turning `lines[idx]` into a setext heading if `idx` is split.
                let followedBySetext: Bool = {
                    guard idx + 1 < lines.count else { return false }
                    let (_, nextFirst) = leadingSpaces(lines[idx + 1])
                    guard nextFirst < lines[idx + 1].end else { return false }
                    let c = bytes[nextFirst]
                    return c == 0x2D || c == 0x3D
                }()
                if prevSafe && nextSafe && !followedBySetext {
                    bestSplitOffset = span.start
                }
            }

            if let opening = fenceDelimiter(span) {
                activeFence = opening
                prevNonBlankLineIndex = idx
                prevNonBlankWasClosingFence = false
                continue
            }

            if trimmedLineMatches(span, 0x24, 0x24) {
                activeDisplayMath = 0x24
                prevNonBlankLineIndex = idx
                prevNonBlankWasClosingFence = false
                continue
            }
            if trimmedLineMatches(span, 0x5C, 0x5B) {
                activeDisplayMath = 0x5B
                prevNonBlankLineIndex = idx
                prevNonBlankWasClosingFence = false
                continue
            }

            prevNonBlankLineIndex = idx
            prevNonBlankWasClosingFence = false
        }

        // Only split if the source is not left inside an unclosed fence? No, even
        // if the tail opens a fence after `bestSplitOffset`, everything before
        // `bestSplitOffset` was closed and unaffected by the tail!
        return bestSplitOffset
    }

    static func blocks(from source: String) -> [ChatMarkdownBlock] {
        if source.allSatisfy(\.isWhitespace) { return [] }
        guard source.utf8.count <= maximumSourceBytes else { return [plainParagraph(source)] }
        let linkNormalized = normalizingEmptyWebLinks(normalizingLineEndings(source))
        let (normalized, mathTable) = ChatMathPreprocessor.protectMath(in: linkNormalized)
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible, languageCode: nil,
            appliesSourcePositionAttributes: true)
        guard let parsed = try? AttributedString(markdown: normalized, options: options) else {
            return [plainParagraph(source)]
        }
        var builder = BlockBuilder(
            parsed: parsed,
            lines: normalized.split(separator: "\n", omittingEmptySubsequences: false),
            mathTable: mathTable)
        return builder.build()
    }

    /// A bulleted item's marker, which changes with how many list items
    /// contain it.
    static func bullet(depth: Int) -> String {
        switch depth {
        case 1: "•"
        case 2: "◦"
        default: "▪"
        }
    }

    private static func plainParagraph(_ source: String) -> ChatMarkdownBlock {
        ChatMarkdownBlock(kind: .paragraph, content: AttributedString(source), text: source)
    }

    /// Source positions count lines; splitting on `\n` alone matches them
    /// only once `\r\n` and lone `\r` endings are gone.
    private static func normalizingLineEndings(_ source: String) -> String {
        guard source.utf8.contains(UInt8(ascii: "\r")) else { return source }
        return source.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Foundation's Markdown parser drops empty-label links like `[](https://...)`
    /// completely. Rewrite them to autolinks `<https://...>` outside code spans
    /// and fenced code blocks while preserving exact line breaks.
    private static func normalizingEmptyWebLinks(_ source: String) -> String {
        guard source.contains("](") else { return source }
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        var result: [String] = []
        result.reserveCapacity(lines.count)
        var fenceChar: Character?
        var fenceLength = 0
        var changed = false

        for line in lines {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let activeChar = fenceChar {
                let runLength = trimmed.prefix(while: { $0 == activeChar }).count
                if runLength >= fenceLength,
                   trimmed.dropFirst(runLength).allSatisfy({ $0 == " " || $0 == "\t" })
                {
                    fenceChar = nil
                    fenceLength = 0
                }
                result.append(String(line))
                continue
            }
            if let first = trimmed.first, first == "`" || first == "~" {
                let runLength = trimmed.prefix(while: { $0 == first }).count
                if runLength >= 3 {
                    fenceChar = first
                    fenceLength = runLength
                    result.append(String(line))
                    continue
                }
            }
            let rewritten = rewriteEmptyWebLinks(inLine: line)
            if rewritten != line {
                changed = true
            }
            result.append(rewritten)
        }
        return changed ? result.joined(separator: "\n") : source
    }

    private static func rewriteEmptyWebLinks(inLine line: Substring) -> String {
        guard line.contains("](") else { return String(line) }
        var output = ""
        output.reserveCapacity(line.count)
        var cursor = line.startIndex
        var inlineCodeTicks = 0

        while cursor < line.endIndex {
            let ch = line[cursor]
            if ch == "`" {
                var end = cursor
                while end < line.endIndex, line[end] == "`" {
                    end = line.index(after: end)
                }
                let runCount = line.distance(from: cursor, to: end)
                if inlineCodeTicks == 0 {
                    inlineCodeTicks = runCount
                } else if inlineCodeTicks == runCount {
                    inlineCodeTicks = 0
                }
                output.append(contentsOf: line[cursor ..< end])
                cursor = end
                continue
            }

            if inlineCodeTicks == 0, ch == "[" {
                let precededByBangOrEscape: Bool = {
                    guard cursor > line.startIndex else { return false }
                    let prev = line[line.index(before: cursor)]
                    return prev == "!" || prev == "\\"
                }()
                if !precededByBangOrEscape,
                   let replacement = matchEmptyWebLink(in: line, from: cursor)
                {
                    output.append("<")
                    output.append(contentsOf: replacement.url)
                    output.append(">")
                    cursor = replacement.nextIndex
                    continue
                }
            }

            output.append(ch)
            cursor = line.index(after: cursor)
        }
        return output
    }

    private static func matchEmptyWebLink(
        in line: Substring,
        from openBracket: Substring.Index
    ) -> (url: Substring, nextIndex: Substring.Index)? {
        var idx = line.index(after: openBracket)
        while idx < line.endIndex, line[idx] == " " || line[idx] == "\t" {
            idx = line.index(after: idx)
        }
        guard idx < line.endIndex, line[idx] == "]" else { return nil }
        idx = line.index(after: idx)
        guard idx < line.endIndex, line[idx] == "(" else { return nil }
        let urlStart = line.index(after: idx)
        let tail = line[urlStart...]
        let lowerPrefix = tail.prefix(8).lowercased()
        guard lowerPrefix.hasPrefix("https://") || lowerPrefix.hasPrefix("http://") else {
            return nil
        }
        var scan = urlStart
        var parenDepth = 0
        while scan < line.endIndex {
            let ch = line[scan]
            if ch.isWhitespace { return nil }
            if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                if parenDepth == 0 {
                    let urlSlice = line[urlStart ..< scan]
                    guard !urlSlice.isEmpty else { return nil }
                    return (urlSlice, line.index(after: scan))
                }
                parenDepth -= 1
            }
            scan = line.index(after: scan)
        }
        return nil
    }
}

/// Which links in an assistant message Chat lets the user open.
///
/// Only web links: http or https with a host. Anything else the model wrote
/// would act on the phone rather than take the user to a page: a relative
/// path or `file:` URL means a file on the Host, which the phone cannot
/// open (Chat previews an image file itself, see `ChatImageLink`),
/// `heeler:` would drive Heeler itself, and `javascript:`, `mailto:`
/// and `data:` run, compose or render something nobody asked for. Such
/// links keep their text and lose their link.
enum ChatLinkPolicy {
    static func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard let host = url.host(percentEncoded: true), !host.isEmpty else { return false }
        return true
    }
}

/// Turns one parsed message into blocks. A value made per call: the parse,
/// the source lines, and the list items whose marker has been placed with
/// the lists they belong to.
private struct BlockBuilder {
    /// A run of consecutive runs that form one block.
    private struct Group {
        enum Role: Equatable {
            /// A leaf block: paragraph, heading, code block, thematic break.
            case leaf
            case table
            /// A raw HTML block. Each is its own run, since each carries its
            /// own source position.
            case html
        }

        let role: Role
        /// The leaf's or table's identity, or the run's ordinal for HTML.
        let key: Int
        /// The first run's intents, innermost first.
        let chain: [PresentationIntent.IntentType]
        var range: Range<AttributedString.Index>
        /// The source lines the group's positioned runs cover, 1-based.
        var firstLine: Int?
        var lastLine: Int?
    }

    let parsed: AttributedString
    let lines: [Substring]
    let mathTable: ChatMathTable
    private var markedItems: Set<Int> = []
    private var markedLists: Set<Int> = []

    init(parsed: AttributedString, lines: [Substring], mathTable: ChatMathTable = .empty) {
        self.parsed = parsed
        self.lines = lines
        self.mathTable = mathTable
    }

    mutating func build() -> [ChatMarkdownBlock] {
        let groups = groups()
        var blocks: [ChatMarkdownBlock] = []
        for (index, group) in groups.enumerated() {
            // The first block the group adds takes the blank line: a marker
            // placed before it, or its own block.
            var blankLine = index > 0 && startsAfterBlankLine(group, after: groups[index - 1])
            let marker = placeMarkers(for: group, into: &blocks, blankLineBefore: &blankLine)
            blocks.append(block(for: group, at: index, in: groups, marker: marker, blankLineBefore: blankLine))
        }
        return blocks
    }

    private func groups() -> [Group] {
        var groups: [Group] = []
        for (ordinal, run) in parsed.runs.enumerated() {
            let chain = run.presentationIntent?.components ?? []
            let role: Group.Role
            let key: Int
            if let leaf = chain.first, run.inlinePresentationIntent?.contains(.blockHTML) != true {
                if let table = chain.first(where: Self.isTable) {
                    role = .table
                    key = table.identity
                } else {
                    role = .leaf
                    key = leaf.identity
                }
            } else {
                role = .html
                key = ordinal
            }
            let covered = run.markdownSourcePosition.map(Self.lines(of:))
            if let last = groups.last, last.role == role, last.key == key {
                groups[groups.count - 1].range = last.range.lowerBound..<run.range.upperBound
                if let covered {
                    groups[groups.count - 1].firstLine = min(last.firstLine ?? covered.lowerBound, covered.lowerBound)
                    groups[groups.count - 1].lastLine = max(last.lastLine ?? covered.upperBound, covered.upperBound)
                }
            } else {
                groups.append(
                    Group(
                        role: role, key: key, chain: chain, range: run.range,
                        firstLine: covered?.lowerBound, lastLine: covered?.upperBound))
            }
        }
        correctLines(in: &groups)
        return groups
    }

    /// The lines a run covers. One that ends at the start of a line, as an
    /// indented code block does on the blank line after it, ends on the
    /// line before.
    private static func lines(of position: AttributedString.MarkdownSourcePosition) -> ClosedRange<Int> {
        let last = position.endColumn == 0 ? position.endLine - 1 : position.endLine
        return position.startLine...max(last, position.startLine)
    }

    /// Corrects the lines the parser reports wrongly or not at all, in
    /// reading order:
    /// - A table that interrupts a paragraph has its header row reported on
    ///   the paragraph's first line, and the paragraph from line 0. The
    ///   table starts above its delimiter row instead, and the paragraph
    ///   runs from there up to the nearest blank line or earlier block.
    /// - A fence left open in a list item runs on to the next block's line.
    ///   The code ends at its last line with text.
    /// - A setext heading's runs leave out its underline.
    /// - Thematic breaks have no position. Each is on the first line before
    ///   the next block that reads as one.
    private func correctLines(in groups: inout [Group]) {
        // The first line reported after each group, which bounds the
        // searches below.
        var nextStart = Array(repeating: lines.count + 1, count: groups.count)
        for index in groups.indices.dropLast().reversed() {
            let next = groups[index + 1].firstLine.flatMap { $0 >= 1 ? $0 : nil } ?? nextStart[index + 1]
            nextStart[index] = min(nextStart[index + 1], next)
        }
        var reached = 0
        var scanned = 0
        var interrupted: Int?
        for index in groups.indices {
            if let first = groups[index].firstLine, first < 1 {
                groups[index].firstLine = nil
                groups[index].lastLine = nil
                interrupted = index
            }
            let depth = groups[index].chain.filter(Self.isQuote).count
            switch (groups[index].role, groups[index].chain.first?.kind) {
            case (.table, _):
                guard let firstCell = groups[index].firstLine,
                    let delimiter = delimiterRow(near: firstCell, quoteDepth: depth)
                else { break }
                let header = max(delimiter - 1, 1)
                groups[index].firstLine = header
                groups[index].lastLine = max(groups[index].lastLine ?? delimiter, delimiter)
                if interrupted == index - 1, header - 1 > reached {
                    var first = header - 1
                    while first - 1 > reached, !isBlankLine(first - 1, quoteDepth: depth) {
                        first -= 1
                    }
                    groups[index - 1].firstLine = first
                    groups[index - 1].lastLine = header - 1
                }
            case (.leaf, .codeBlock?):
                guard let first = groups[index].firstLine, var last = groups[index].lastLine else { break }
                last = min(last, nextStart[index] - 1)
                while last > first, isBlankLine(last, quoteDepth: depth) {
                    last -= 1
                }
                groups[index].lastLine = max(last, first)
            case (.leaf, .header?):
                if let last = groups[index].lastLine, last < lines.count, isUnderlinedHeading(groups[index]) {
                    groups[index].lastLine = last + 1
                }
            case (.leaf, .thematicBreak?) where groups[index].firstLine == nil:
                // Lines already searched are skipped, so the searches
                // together stay linear.
                let start = max(reached, scanned)
                let end = min(nextStart[index] - 1, lines.count)
                if start < end, let found = (start..<end).first(where: { Self.readsAsThematicBreak(lines[$0]) }) {
                    groups[index].firstLine = found + 1
                    groups[index].lastLine = found + 1
                    scanned = found + 1
                } else {
                    scanned = max(scanned, end)
                }
            default:
                break
            }
            reached = max(reached, groups[index].lastLine ?? reached)
        }
    }

    /// The delimiter row of a table whose first reported cell is on `line`.
    ///
    /// Only cells carry source positions, and the header row's are wrong
    /// when the table interrupts a paragraph (body rows stay right). The
    /// delimiter row is searched for over the unbroken lines from there,
    /// downward and then upward, since a table holds no blank line.
    private func delimiterRow(near line: Int, quoteDepth: Int) -> Int? {
        guard !lines.isEmpty else { return nil }
        func search(from line: Int, step: Int) -> Int? {
            var line = line
            while (1...lines.count).contains(line), !isBlankLine(line, quoteDepth: quoteDepth) {
                if Self.isDelimiterRow(Self.droppingQuoteMarkers(lines[line - 1], depth: quoteDepth)) {
                    return line
                }
                line += step
            }
            return nil
        }
        let first = min(max(line, 1), lines.count)
        return search(from: first, step: 1) ?? search(from: first - 1, step: -1)
    }

    /// Whether a heading is set with an underline (`Title` over `---`)
    /// rather than `#` marks: no `#` comes before its text on its line.
    private func isUnderlinedHeading(_ group: Group) -> Bool {
        guard let start = parsed[group.range].runs.lazy.compactMap({ $0.markdownSourcePosition }).first,
            lines.indices.contains(start.startLine - 1)
        else { return false }
        let before = lines[start.startLine - 1].utf8.prefix(max(start.startColumn - 1, 0))
        return !before.contains(UInt8(ascii: "#"))
    }

    /// Whether the terminal shows a blank line between the group and the
    /// one before it. See `ChatMarkdown` for the rules.
    private func startsAfterBlankLine(_ group: Group, after previous: Group) -> Bool {
        let laterItem = startsLaterItem(group)
        if previous.role == .leaf, case .header? = previous.chain.first?.kind,
            Self.keepsBlankLineAfterHeading(previous, before: group, laterItem: laterItem)
        {
            return true
        }
        if Self.isTopLevelTable(group) || Self.isTopLevelTable(previous)
            || Self.isInTopLevelQuote(group) != Self.isInTopLevelQuote(previous)
        {
            return true
        }
        if previous.role == .table, let decided = Self.blankLineAfterTable(previous, before: group, laterItem: laterItem) {
            return decided
        }
        guard let last = previous.lastLine, let first = group.firstLine else { return !laterItem }
        let depth = max(group.chain.filter(Self.isQuote).count, previous.chain.filter(Self.isQuote).count)
        let blankLines = first > last + 1 ? ((last + 1)..<first).filter { isBlankLine($0, quoteDepth: depth) }.count : 0
        return blankLines >= (laterItem ? 2 : 1)
    }

    /// Whether the terminal keeps the blank line after a heading before the
    /// group. Its text keeps it everywhere but in a top-level list, which it
    /// lays out item by item: there the blank line reaches only the rest of
    /// the heading's item (or of its quote, for a heading in a quote in the
    /// item) and the items after it.
    private static func keepsBlankLineAfterHeading(_ heading: Group, before group: Group, laterItem: Bool) -> Bool {
        guard let outermost = heading.chain.last, isList(outermost),
            let item = heading.chain.firstIndex(where: isListItem)
        else { return true }
        if let quote = heading.chain[..<item].last(where: isQuote) {
            return group.chain.contains { $0.identity == quote.identity }
        }
        return laterItem || group.chain.contains { $0.identity == heading.chain[item].identity }
    }

    private static func isTopLevelTable(_ group: Group) -> Bool {
        group.role == .table && group.chain.last.map(isTable) == true
    }

    /// Whether the group is in a quote outside every list.
    private static func isInTopLevelQuote(_ group: Group) -> Bool {
        group.chain.last.map(isQuote) ?? false
    }

    /// Whether the terminal shows a blank line between a table inside a
    /// list or quote and the group, where the source does not decide: one
    /// before the rest of the table's quote, one before the next item after
    /// an item the table ends, and none before the rest of that item (the
    /// terminal's parser takes any blank lines there into the table).
    private static func blankLineAfterTable(_ table: Group, before group: Group, laterItem: Bool) -> Bool? {
        guard let position = table.chain.firstIndex(where: isTable) else { return nil }
        let containers = table.chain[(position + 1)...]
        if let quote = containers.first(where: isQuote) {
            return group.chain.contains { $0.identity == quote.identity } ? true : nil
        }
        guard let item = containers.first, isListItem(item) else { return nil }
        if laterItem {
            return true
        }
        return group.chain.contains { $0.identity == item.identity } ? false : nil
    }

    /// Whether the group starts an item that follows another item of its
    /// list, rather than a list's first item or more of an item. The
    /// outermost item it starts decides; any inside that one start nested
    /// lists.
    private func startsLaterItem(_ group: Group) -> Bool {
        let chain = group.chain
        guard
            let position = chain.indices.last(where: { index in
                Self.isListItem(chain[index]) && !markedItems.contains(chain[index].identity)
            }),
            chain.indices.contains(position + 1)
        else { return false }
        return markedLists.contains(chain[position + 1].identity)
    }

    /// Whether a source line, numbered from 1, is blank once `quoteDepth`
    /// quote markers are removed.
    private func isBlankLine(_ number: Int, quoteDepth: Int) -> Bool {
        guard lines.indices.contains(number - 1) else { return false }
        return Self.droppingQuoteMarkers(lines[number - 1], depth: quoteDepth).allSatisfy(\.isWhitespace)
    }

    /// Places the marker of every list item the group starts. A paragraph
    /// directly inside its item carries the marker itself, which it returns.
    /// Anything else (a code block, a table, a nested list's first item)
    /// gets an empty block with the marker before it, so no item loses its
    /// bullet or number. The first marker block placed takes the group's
    /// blank line.
    private mutating func placeMarkers(
        for group: Group, into blocks: inout [ChatMarkdownBlock], blankLineBefore: inout Bool
    ) -> String? {
        let chain = group.chain
        let itemPositions = chain.indices.filter { Self.isListItem(chain[$0]) }.reversed()
        var ownMarker: String?
        for (depthIndex, position) in itemPositions.enumerated() {
            let item = chain[position]
            guard markedItems.insert(item.identity).inserted else { continue }
            let depth = depthIndex + 1
            let list = chain.indices.contains(position + 1) ? chain[position + 1] : nil
            if let list {
                markedLists.insert(list.identity)
            }
            let marker = Self.marker(for: item, in: list, depth: depth)
            if group.role == .leaf, position == 1, Self.isParagraph(chain[0]) {
                ownMarker = marker
            } else {
                let outerQuotes = chain[(position + 1)...].filter(Self.isQuote).count
                blocks.append(
                    ChatMarkdownBlock(
                        kind: .listItem(marker: marker), content: AttributedString(), text: marker,
                        listDepth: depth, quoteDepth: outerQuotes, blankLineBefore: blankLineBefore))
                blankLineBefore = false
            }
        }
        return ownMarker
    }

    private func block(
        for group: Group, at index: Int, in groups: [Group], marker: String?, blankLineBefore: Bool
    ) -> ChatMarkdownBlock {
        let chain = group.chain
        let listDepth = chain.filter(Self.isListItem).count
        let quoteDepth = chain.filter(Self.isQuote).count
        func make(_ kind: ChatMarkdownBlock.Kind, _ text: String) -> ChatMarkdownBlock {
            ChatMarkdownBlock(
                kind: kind, content: AttributedString(text), text: text,
                listDepth: listDepth, quoteDepth: quoteDepth, blankLineBefore: blankLineBefore)
        }

        switch group.role {
        case .html:
            let raw = Self.droppingFinalNewline(String(parsed[group.range].characters))
            return make(.html, mathTable.restoringRaw(in: raw))
        case .table:
            let rawSource = tableText(for: group, at: index, in: groups, quoteDepth: quoteDepth)
            let source = mathTable.expandingPlainText(in: rawSource)
            return ChatMarkdownBlock(
                kind: .table, content: AttributedString(source), text: source,
                listDepth: listDepth, quoteDepth: quoteDepth, blankLineBefore: blankLineBefore,
                table: tableCells(group, source: rawSource))
        case .leaf:
            break
        }
        switch chain.first?.kind {
        case .codeBlock(let hint)?:
            // Any language: each line is judged on its own text.
            let language = hint?.split(whereSeparator: \.isWhitespace).first.map(String.init)
            let rawText = Self.droppingFinalNewline(String(parsed[group.range].characters))
            let text = mathTable.restoringRaw(in: rawText)
            return ChatMarkdownBlock(
                kind: .code(language: language), content: ChatImageLink.markingLines(text), text: text,
                listDepth: listDepth, quoteDepth: quoteDepth, blankLineBefore: blankLineBefore)
        case .thematicBreak?:
            return make(.thematicBreak, "")
        default:
            let isDisplayMath = marker == nil
                && chain.first?.kind == .paragraph
                && mathTable.isStandaloneDisplayMath(String(parsed[group.range].characters))
            var content = inlineContent(group.range)
            var marker = marker
            if let bullet = marker, let task = Self.taskMarker(starting: content, bullet: bullet) {
                content.removeSubrange(..<content.characters.index(content.startIndex, offsetBy: 4))
                marker = task
            }
            let plain = String(content.characters)
            let kind: ChatMarkdownBlock.Kind
            let text: String
            if case .header(let level)? = chain.first?.kind {
                kind = .heading(level: level)
                text = plain
            } else if let marker {
                kind = .listItem(marker: marker)
                text = "\(marker) \(plain)"
            } else {
                kind = .paragraph
                text = plain
            }
            return ChatMarkdownBlock(
                kind: kind, content: content, text: text, listDepth: listDepth, quoteDepth: quoteDepth,
                blankLineBefore: blankLineBefore, isDisplayMath: isDisplayMath)
        }
    }

    /// The runs as inline content: block attributes and source positions
    /// removed, images reduced to their alt text, unsafe links reduced to
    /// their text, and breaks spelled as the characters they render as.
    /// Paths to image files are marked (`ChatImageLink`): a code span or
    /// link that is one, a Markdown image of one, whose text is its file's
    /// name when it has no alt text, and absolute paths in plain text.
    private func inlineContent(_ range: Range<AttributedString.Index>) -> AttributedString {
        var content = AttributedString()
        let slice = parsed[range]
        for run in slice.runs {
            var attributes = run.attributes
            var text = String(slice[run.range].characters)
            let imageSource = attributes.imageURL.flatMap(ChatImageLink.path(linkedBy:))
            if let imageSource, text.allSatisfy({ $0 == "\u{FFFC}" }) {
                text = RemoteHostPath.lastComponent(of: imageSource)
            }
            var imagePath = imageSource
            var filePath: String?
            let unlinkedText = attributes.link == nil && attributes.imageURL == nil
            attributes.presentationIntent = nil
            attributes.markdownSourcePosition = nil
            attributes.imageURL = nil
            if let link = attributes.link, !ChatLinkPolicy.allows(link) {
                imagePath = imagePath ?? ChatImageLink.path(linkedBy: link)
                filePath = ChatFileLink.destination(link)
                attributes.link = nil
            }
            if attributes.inlinePresentationIntent?.contains(.code) == true {
                text = mathTable.restoringRaw(in: text)
                if attributes.link == nil {
                    imagePath = imagePath ?? ChatImageLink.path(written: text)
                    if unlinkedText { filePath = ChatFileLink.written(text) }
                }
            }
            if var intent = attributes.inlinePresentationIntent {
                // `Text` ignores both break intents and draws the characters,
                // so the characters must be the break. A soft break breaks
                // the line too, as in both programs' terminals; a space would
                // also wrongly part two Chinese sentences.
                if !intent.isDisjoint(with: [.softBreak, .lineBreak]) {
                    text = "\n"
                    intent.subtract([.softBreak, .lineBreak])
                }
                attributes.inlinePresentationIntent = intent.isEmpty ? nil : intent
            }
            // A web link around an image keeps its destination.
            if let imagePath, attributes.link == nil {
                var piece = AttributedString(mathTable.expandingPlainText(in: text), attributes: attributes)
                piece[ChatImageLink.PathAttribute.self] = imagePath
                content.append(piece)
            } else if let filePath, attributes.link == nil {
                var piece = AttributedString(mathTable.expandingPlainText(in: text), attributes: attributes)
                piece[ChatFileLink.self] = filePath
                content.append(piece)
            } else if mathTable.containsPlaceholder(in: text),
                attributes.inlinePresentationIntent?.contains(.code) != true
            {
                mathTable.appendRendered(
                    text,
                    attributes: attributes,
                    markingImageLinks: unlinkedText,
                    to: &content)
            } else if unlinkedText, attributes.inlinePresentationIntent?.contains(.code) != true {
                ChatImageLink.append(text, attributes: attributes, to: &content)
            } else {
                content.append(AttributedString(text, attributes: attributes))
            }
        }
        return content
    }

    /// A table's source lines, with quote markers and the common indent
    /// removed so the table reads as if written on its own. It starts at
    /// its header row (see `correctLines`), and its end grows from the last
    /// reported row over unbroken lines (rows of empty cells report nothing)
    /// until the next block's start.
    private func tableText(for group: Group, at index: Int, in groups: [Group], quoteDepth: Int) -> String {
        guard let firstLine = group.firstLine, let lastLine = group.lastLine, !lines.isEmpty else {
            return cellText(group.range)
        }
        func content(_ number: Int) -> Substring {
            Self.droppingQuoteMarkers(lines[number - 1], depth: quoteDepth)
        }

        let start = min(max(firstLine, 1), lines.count)
        var end = min(max(lastLine, start), lines.count)
        let nextBlock = groups[(index + 1)...].compactMap(\.firstLine).filter { $0 > end }.min()
        let limit = min(nextBlock.map { $0 - 1 } ?? lines.count, lines.count)
        while end + 1 <= limit, !isBlankLine(end + 1, quoteDepth: quoteDepth) { end += 1 }

        var rows = (start...end).map(content)
        while let row = rows.last, row.allSatisfy(\.isWhitespace) { rows.removeLast() }
        while let row = rows.first, row.allSatisfy(\.isWhitespace) { rows.removeFirst() }
        let indent = rows.filter { !$0.allSatisfy(\.isWhitespace) }
            .map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
        return rows.map { $0.dropFirst(indent) }.joined(separator: "\n")
    }

    /// Use the parser's row/column coordinates rather than splitting pipes:
    /// escaped pipes, inline code and empty cells must not shift columns.
    private func tableCells(_ group: Group, source: String) -> ChatMarkdownBlock.Table? {
        guard let table = group.chain.first(where: Self.isTable), case .table(let columns) = table.kind,
            !columns.isEmpty else { return nil }
        let alignments: [ChatMarkdownBlock.Table.Alignment] = columns.map { column in
            switch column.alignment {
            case .center: .center
            case .right: .right
            default: .left
            }
        }
        // Empty rows carry no runs. The source includes the delimiter, which
        // is not a displayed row; all other lines belong to the table.
        let empty = Array(repeating: AttributedString(), count: columns.count)
        var rows = Array(repeating: empty, count: max(1, source.split(separator: "\n").count - 1))
        for run in parsed[group.range].runs {
            let chain = run.presentationIntent?.components ?? []
            guard let cell = chain.first(where: Self.isTableCell), case .tableCell(let column) = cell.kind,
                let row = chain.first(where: Self.isTableRow), columns.indices.contains(column) else { continue }
            let rowIndex: Int
            switch row.kind {
            case .tableHeaderRow: rowIndex = 0
            case .tableRow(let index): rowIndex = index
            default: continue
            }
            guard rowIndex >= 0 else { continue }
            while rows.count <= rowIndex { rows.append(empty) }
            rows[rowIndex][column].append(inlineContent(run.range))
        }
        return .init(columns: alignments, rows: rows)
    }

    /// A table without source positions: its cells as text, one row per
    /// line, separated by pipes.
    private func cellText(_ range: Range<AttributedString.Index>) -> String {
        var rows: [[String]] = []
        var rowIdentity: Int?
        var cellIdentity: Int?
        let slice = parsed[range]
        for run in slice.runs {
            let chain = run.presentationIntent?.components ?? []
            let row = chain.first(where: Self.isTableRow)?.identity
            let cell = chain.first(where: Self.isTableCell)?.identity
            let text = String(slice[run.range].characters)
            if rows.isEmpty || row != rowIdentity {
                rows.append([text])
            } else if cell != cellIdentity {
                rows[rows.count - 1].append(text)
            } else {
                rows[rows.count - 1][rows[rows.count - 1].count - 1] += text
            }
            rowIdentity = row
            cellIdentity = cell
        }
        return rows.map { "| " + $0.joined(separator: " | ") + " |" }.joined(separator: "\n")
    }

    private static func marker(
        for item: PresentationIntent.IntentType, in list: PresentationIntent.IntentType?, depth: Int
    ) -> String {
        if case .orderedList? = list?.kind, case .listItem(let ordinal) = item.kind {
            return "\(ordinal)."
        }
        return ChatMarkdown.bullet(depth: depth)
    }

    /// The task marker for a bulleted item whose text starts with a GFM
    /// task box, `[ ]`, `[x]` or `[X]` and then a space or line break, and
    /// is not code.
    private static func taskMarker(starting content: AttributedString, bullet: String) -> String? {
        guard (1...3).contains(where: { ChatMarkdown.bullet(depth: $0) == bullet }) else { return nil }
        let start = content.characters.prefix(4)
        guard start.count == 4, let space = start.last, space == " " || space == "\t" || space == "\n",
            content.runs.first?.inlinePresentationIntent?.contains(.code) != true else { return nil }
        switch String(start.prefix(3)) {
        case "[ ]": return ChatMarkdownBlock.openTask
        case "[x]", "[X]": return ChatMarkdownBlock.doneTask
        default: return nil
        }
    }

    /// A GFM delimiter row: cells of dashes, optionally colon-aligned,
    /// separated by pipes, such as `| --- | :-: |`.
    private static func isDelimiterRow(_ line: Substring) -> Bool {
        var row = line.trimmingCharacters(in: .whitespaces)[...]
        if row.first == "|" {
            row = row.dropFirst()
        }
        if row.last == "|" {
            row = row.dropLast()
        }
        let cells = row.split(separator: "|", omittingEmptySubsequences: false)
        return !cells.isEmpty && cells.allSatisfy { cell in
            var dashes = cell.trimmingCharacters(in: .whitespaces)[...]
            if dashes.first == ":" {
                dashes = dashes.dropFirst()
            }
            if dashes.last == ":" {
                dashes = dashes.dropLast()
            }
            return !dashes.isEmpty && dashes.allSatisfy { $0 == "-" }
        }
    }

    /// A thematic break's line: three or more of one of `-`, `*` and `_`,
    /// with nothing else but spaces and tabs.
    private static func isThematicBreak(_ line: Substring) -> Bool {
        let marks = line.filter { $0 != " " && $0 != "\t" }
        guard let mark = marks.first, "-*_".contains(mark), marks.count >= 3 else { return false }
        return marks.allSatisfy { $0 == mark }
    }

    /// Whether a line is a thematic break once any quote and list markers
    /// before it are removed, as in `> ***` or `- ***`.
    private static func readsAsThematicBreak(_ line: Substring) -> Bool {
        var rest = line
        while !isThematicBreak(rest) {
            let marked = rest.drop { $0 == " " || $0 == "\t" }
            if marked.first == ">" {
                rest = marked.dropFirst()
            } else if let marker = listMarkerLength(marked) {
                rest = marked.dropFirst(marker)
            } else {
                return false
            }
        }
        return true
    }

    /// The length of the list item marker the text starts with: `-`, `*`
    /// or `+`, or up to nine digits and `.` or `)`, then a space, a tab or
    /// the end of the line.
    private static func listMarkerLength(_ text: Substring) -> Int? {
        let digits = text.prefix { $0.isASCII && $0.isNumber }.count
        let length: Int
        if digits > 0 {
            guard digits <= 9, let delimiter = text.dropFirst(digits).first, delimiter == "." || delimiter == ")"
            else { return nil }
            length = digits + 1
        } else {
            guard let bullet = text.first, "-*+".contains(bullet) else { return nil }
            length = 1
        }
        let after = text.dropFirst(length).first
        return after == nil || after == " " || after == "\t" ? length : nil
    }

    /// Removes up to `depth` block quote markers: any indent (in a list item,
    /// the item's content is indented), `>`, and one optional space each.
    private static func droppingQuoteMarkers(_ line: Substring, depth: Int) -> Substring {
        var rest = line
        for _ in 0..<depth {
            let marked = rest.drop { $0 == " " || $0 == "\t" }
            guard marked.first == ">" else { break }
            rest = marked.dropFirst()
            if rest.first == " " {
                rest = rest.dropFirst()
            }
        }
        return rest
    }

    /// Code and HTML blocks end with the newline of their last line, which
    /// would draw as an empty line.
    private static func droppingFinalNewline(_ text: String) -> String {
        text.hasSuffix("\n") ? String(text.dropLast()) : text
    }

    private static func isListItem(_ component: PresentationIntent.IntentType) -> Bool {
        if case .listItem = component.kind { return true }
        return false
    }

    private static func isList(_ component: PresentationIntent.IntentType) -> Bool {
        switch component.kind {
        case .orderedList, .unorderedList: return true
        default: return false
        }
    }

    private static func isQuote(_ component: PresentationIntent.IntentType) -> Bool {
        if case .blockQuote = component.kind { return true }
        return false
    }

    private static func isParagraph(_ component: PresentationIntent.IntentType) -> Bool {
        if case .paragraph = component.kind { return true }
        return false
    }

    private static func isTable(_ component: PresentationIntent.IntentType) -> Bool {
        if case .table = component.kind { return true }
        return false
    }

    private static func isTableRow(_ component: PresentationIntent.IntentType) -> Bool {
        switch component.kind {
        case .tableHeaderRow, .tableRow: return true
        default: return false
        }
    }

    private static func isTableCell(_ component: PresentationIntent.IntentType) -> Bool {
        if case .tableCell = component.kind { return true }
        return false
    }
}

extension ChatMarkdown {
    /// Markdown as plain lines, for a row that previews it without drawing
    /// it (Pi's compaction and branch summaries): one line per block,
    /// headings without their `#`, list items with their marker and without
    /// a task checkbox. HTML blocks, such as Pi's `<read-files>` list, and
    /// thematic breaks leave nothing.
    static func plainText(_ source: String) -> String {
        blocks(from: source).compactMap { block -> String? in
            switch block.kind {
            case .html, .thematicBreak:
                return nil
            case .listItem(let marker):
                let prefix = marker + " "
                guard block.text.hasPrefix(prefix) else { return block.text }
                var item = block.text.dropFirst(prefix.count)
                for box in ["[ ] ", "[x] ", "[X] "] where item.hasPrefix(box) {
                    item = item.dropFirst(box.count)
                }
                let isTask = marker == ChatMarkdownBlock.openTask || marker == ChatMarkdownBlock.doneTask
                return (isTask ? bullet(depth: block.listDepth) + " " : prefix) + item
            default:
                return block.text
            }
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }
}

/// Extracted LaTeX math spans keyed by collision-free private-use placeholders
/// so Foundation's Markdown parser leaves underscores, backslashes, and braces
/// inside math expressions untouched while still parsing surrounding emphasis,
/// headings, lists, quotes, and tables.
struct ChatMathTable: Sendable {
    struct Entry: Sendable {
        let raw: String
        let expression: String
        let isDisplay: Bool
    }

    static let empty = ChatMathTable(openSentinel: "\u{E000}", closeSentinel: "\u{E001}", entries: [])

    let openSentinel: Character
    let closeSentinel: Character
    let entries: [Entry]

    var isEmpty: Bool { entries.isEmpty }

    func placeholder(at index: Int) -> String {
        "\(openSentinel)HM\(index)\(closeSentinel)"
    }

    func containsPlaceholder(in text: String) -> Bool {
        !entries.isEmpty && text.contains(openSentinel)
    }

    func isStandaloneDisplayMath(_ text: String) -> Bool {
        guard !entries.isEmpty else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = parseWholePlaceholder(trimmed), entries.indices.contains(index) else {
            return false
        }
        return entries[index].isDisplay
    }

    func restoringRaw(in text: String) -> String {
        guard containsPlaceholder(in: text) else { return text }
        return replacingPlaceholders(in: text) { entries[$0].raw }
    }

    func expandingPlainText(in text: String) -> String {
        guard containsPlaceholder(in: text) else { return text }
        return replacingPlaceholders(in: text) { index in
            String(ChatMathRenderer.render(entries[index].expression, inheriting: AttributeContainer()).characters)
        }
    }

    func appendRendered(
        _ text: String,
        attributes: AttributeContainer,
        markingImageLinks: Bool,
        to output: inout AttributedString
    ) {
        guard containsPlaceholder(in: text) else {
            if markingImageLinks {
                ChatImageLink.append(text, attributes: attributes, to: &output)
            } else {
                output.append(AttributedString(text, attributes: attributes))
            }
            return
        }

        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard let openIndex = text[cursor...].firstIndex(of: openSentinel) else {
                let tail = String(text[cursor...])
                if markingImageLinks {
                    ChatImageLink.append(tail, attributes: attributes, to: &output)
                } else {
                    output.append(AttributedString(tail, attributes: attributes))
                }
                break
            }
            if openIndex > cursor {
                let prefix = String(text[cursor..<openIndex])
                if markingImageLinks {
                    ChatImageLink.append(prefix, attributes: attributes, to: &output)
                } else {
                    output.append(AttributedString(prefix, attributes: attributes))
                }
            }
            if let match = matchPlaceholder(in: text, at: openIndex), entries.indices.contains(match.index) {
                output.append(ChatMathRenderer.render(entries[match.index].expression, inheriting: attributes))
                cursor = match.nextIndex
            } else {
                let next = text.index(after: openIndex)
                output.append(AttributedString(String(text[openIndex..<next]), attributes: attributes))
                cursor = next
            }
        }
    }

    private func replacingPlaceholders(in text: String, replacement: (Int) -> String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard let openIndex = text[cursor...].firstIndex(of: openSentinel) else {
                result.append(contentsOf: text[cursor...])
                break
            }
            result.append(contentsOf: text[cursor..<openIndex])
            if let match = matchPlaceholder(in: text, at: openIndex), entries.indices.contains(match.index) {
                result.append(replacement(match.index))
                cursor = match.nextIndex
            } else {
                result.append(text[openIndex])
                cursor = text.index(after: openIndex)
            }
        }
        return result
    }

    private func parseWholePlaceholder(_ text: String) -> Int? {
        guard !text.isEmpty,
            let match = matchPlaceholder(in: text, at: text.startIndex),
            match.nextIndex == text.endIndex
        else { return nil }
        return match.index
    }

    private func matchPlaceholder(in text: String, at openIndex: String.Index) -> (index: Int, nextIndex: String.Index)? {
        guard openIndex < text.endIndex, text[openIndex] == openSentinel else { return nil }
        var i = text.index(after: openIndex)
        guard i < text.endIndex, text[i] == "H" else { return nil }
        i = text.index(after: i)
        guard i < text.endIndex, text[i] == "M" else { return nil }
        i = text.index(after: i)
        let digitsStart = i
        while i < text.endIndex, text[i].isASCII, text[i].isNumber {
            i = text.index(after: i)
        }
        guard i > digitsStart, i < text.endIndex, text[i] == closeSentinel,
            let index = Int(text[digitsStart..<i])
        else { return nil }
        return (index, text.index(after: i))
    }
}

/// Scans normalized Markdown outside fenced code blocks and inline code spans,
/// replacing LaTeX math spans (`$...$`, `$$...$$`, `\(...\)`, `\[...\]`) with
/// placeholders stored in `ChatMathTable`.
enum ChatMathPreprocessor {
    static func protectMath(in source: String) -> (String, ChatMathTable) {
        guard source.contains("$") || source.contains("\\(") || source.contains("\\[") else {
            return (source, .empty)
        }

        let (openSentinel, closeSentinel) = pickSentinels(avoiding: source)
        var entries: [ChatMathTable.Entry] = []

        func register(raw: String, expression: String, isDisplay: Bool) -> String {
            let idx = entries.count
            entries.append(.init(raw: raw, expression: expression, isDisplay: isDisplay))
            return "\(openSentinel)HM\(idx)\(closeSentinel)"
        }

        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        var outputLines: [String] = []
        outputLines.reserveCapacity(lines.count)

        var fenceChar: Character?
        var fenceLength = 0

        enum MultilineMathKind {
            case doubleDollar
            case bracket
        }
        var activeMultiline: MultilineMathKind?
        var multilineRawLines: [Substring] = []
        var multilineBodyLines: [String] = []
        var multilinePrefixIndent = ""

        for line in lines {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            let trimmedBoth = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))

            if let activeChar = fenceChar {
                let runLength = trimmed.prefix(while: { $0 == activeChar }).count
                if runLength >= fenceLength,
                    trimmed.dropFirst(runLength).allSatisfy({ $0 == " " || $0 == "\t" })
                {
                    fenceChar = nil
                    fenceLength = 0
                }
                outputLines.append(String(line))
                continue
            }

            if let kind = activeMultiline {
                multilineRawLines.append(line)
                switch kind {
                case .doubleDollar:
                    if trimmedBoth == "$$" {
                        let raw = multilineRawLines.map(String.init).joined(separator: "\n")
                        let expr = multilineBodyLines.joined(separator: "\n")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        appendDisplayBlock(
                            placeholder: register(raw: raw, expression: expr, isDisplay: true),
                            indent: multilinePrefixIndent,
                            to: &outputLines)
                        activeMultiline = nil
                        multilineRawLines.removeAll(keepingCapacity: true)
                        multilineBodyLines.removeAll(keepingCapacity: true)
                        continue
                    }
                    if trimmedBoth.hasSuffix("$$"), !isEscapedSuffix(trimmedBoth, suffixCount: 2) {
                        let tailBody = String(trimmedBoth.dropLast(2))
                        if !tailBody.isEmpty { multilineBodyLines.append(tailBody) }
                        let raw = multilineRawLines.map(String.init).joined(separator: "\n")
                        let expr = multilineBodyLines.joined(separator: "\n")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        appendDisplayBlock(
                            placeholder: register(raw: raw, expression: expr, isDisplay: true),
                            indent: multilinePrefixIndent,
                            to: &outputLines)
                        activeMultiline = nil
                        multilineRawLines.removeAll(keepingCapacity: true)
                        multilineBodyLines.removeAll(keepingCapacity: true)
                        continue
                    }
                    multilineBodyLines.append(String(line))
                    continue

                case .bracket:
                    if trimmedBoth == "\\]" {
                        let raw = multilineRawLines.map(String.init).joined(separator: "\n")
                        let expr = multilineBodyLines.joined(separator: "\n")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        appendDisplayBlock(
                            placeholder: register(raw: raw, expression: expr, isDisplay: true),
                            indent: multilinePrefixIndent,
                            to: &outputLines)
                        activeMultiline = nil
                        multilineRawLines.removeAll(keepingCapacity: true)
                        multilineBodyLines.removeAll(keepingCapacity: true)
                        continue
                    }
                    if trimmedBoth.hasSuffix("\\]"), !isEscapedSuffix(trimmedBoth, suffixCount: 2) {
                        let tailBody = String(trimmedBoth.dropLast(2))
                        if !tailBody.isEmpty { multilineBodyLines.append(tailBody) }
                        let raw = multilineRawLines.map(String.init).joined(separator: "\n")
                        let expr = multilineBodyLines.joined(separator: "\n")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        appendDisplayBlock(
                            placeholder: register(raw: raw, expression: expr, isDisplay: true),
                            indent: multilinePrefixIndent,
                            to: &outputLines)
                        activeMultiline = nil
                        multilineRawLines.removeAll(keepingCapacity: true)
                        multilineBodyLines.removeAll(keepingCapacity: true)
                        continue
                    }
                    multilineBodyLines.append(String(line))
                    continue
                }
            }

            let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
            let leadingSpaceWidth = leadingSpaces.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }

            if leadingSpaceWidth <= 3, let first = trimmed.first, first == "`" || first == "~" {
                let runLength = trimmed.prefix(while: { $0 == first }).count
                if runLength >= 3 {
                    fenceChar = first
                    fenceLength = runLength
                    outputLines.append(String(line))
                    continue
                }
            }

            // Indented code block lines (4+ spaces) outside lists are left untouched
            // as a further safety layer; BlockBuilder also restores raw math inside
            // any `.code` block.
            if leadingSpaceWidth <= 3 {
                if trimmedBoth == "$$" {
                    activeMultiline = .doubleDollar
                    multilineRawLines = [line]
                    multilineBodyLines = []
                    multilinePrefixIndent = String(leadingSpaces)
                    continue
                }
                if trimmedBoth == "\\[" {
                    activeMultiline = .bracket
                    multilineRawLines = [line]
                    multilineBodyLines = []
                    multilinePrefixIndent = String(leadingSpaces)
                    continue
                }
                if trimmedBoth.hasPrefix("$$"),
                    !trimmedBoth.dropFirst(2).contains("$$")
                {
                    let remainder = String(trimmedBoth.dropFirst(2))
                    activeMultiline = .doubleDollar
                    multilineRawLines = [line]
                    multilineBodyLines = remainder.isEmpty ? [] : [remainder]
                    multilinePrefixIndent = String(leadingSpaces)
                    continue
                }
                if trimmedBoth.hasPrefix("\\["),
                    !trimmedBoth.dropFirst(2).contains("\\]")
                {
                    let remainder = String(trimmedBoth.dropFirst(2))
                    activeMultiline = .bracket
                    multilineRawLines = [line]
                    multilineBodyLines = remainder.isEmpty ? [] : [remainder]
                    multilinePrefixIndent = String(leadingSpaces)
                    continue
                }
            }

            // Single-line standalone display math (`$$...$$` or `\[...\]`).
            if leadingSpaceWidth == 0,
                let singleDisplay = matchStandaloneSingleLineDisplay(trimmedBoth)
            {
                let placeholder = register(
                    raw: String(line),
                    expression: singleDisplay,
                    isDisplay: true)
                appendDisplayBlock(placeholder: placeholder, indent: "", to: &outputLines)
                continue
            }

            // If previous emitted line was a standalone display math placeholder
            // and this line is non-blank, ensure a blank line separates them.
            if let last = outputLines.last,
                last.contains(openSentinel),
                !trimmedBoth.isEmpty,
                entries.last?.isDisplay == true,
                last.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                    == "\(openSentinel)HM\(entries.count - 1)\(closeSentinel)"
            {
                outputLines.append("")
            }

            let rewritten = rewriteInlineMath(in: line, register: register)
            outputLines.append(rewritten)
        }

        // Unclosed multi-line math (e.g. while streaming): emit raw lines verbatim.
        if activeMultiline != nil {
            for rawLine in multilineRawLines {
                outputLines.append(String(rawLine))
            }
        }

        guard !entries.isEmpty else { return (source, .empty) }
        return (
            outputLines.joined(separator: "\n"),
            ChatMathTable(openSentinel: openSentinel, closeSentinel: closeSentinel, entries: entries)
        )
    }

    private static func appendDisplayBlock(
        placeholder: String,
        indent: String,
        to outputLines: inout [String]
    ) {
        if let last = outputLines.last, !last.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).isEmpty {
            outputLines.append("")
        }
        outputLines.append(indent + placeholder)
    }

    private static func matchStandaloneSingleLineDisplay(_ trimmed: String) -> String? {
        if trimmed.count > 4, trimmed.hasPrefix("$$"), trimmed.hasSuffix("$$"),
            !isEscapedSuffix(trimmed, suffixCount: 2)
        {
            let inner = String(trimmed.dropFirst(2).dropLast(2))
            if !inner.contains("$$"), !inner.trimmingCharacters(in: .whitespaces).isEmpty {
                return inner.trimmingCharacters(in: .whitespaces)
            }
        }
        if trimmed.count > 4, trimmed.hasPrefix("\\["), trimmed.hasSuffix("\\]"),
            !isEscapedSuffix(trimmed, suffixCount: 2)
        {
            let inner = String(trimmed.dropFirst(2).dropLast(2))
            if !inner.contains("\\]"), !inner.trimmingCharacters(in: .whitespaces).isEmpty {
                return inner.trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func rewriteInlineMath(
        in line: Substring,
        register: (String, String, Bool) -> String
    ) -> String {
        guard line.contains("$") || line.contains("\\(") || line.contains("\\[") else {
            return String(line)
        }
        let chars = Array(line)
        let n = chars.count
        var output = ""
        output.reserveCapacity(n)
        var i = 0
        var inlineCodeTicks = 0

        while i < n {
            let ch = chars[i]
            if ch == "`" {
                var end = i
                while end < n, chars[end] == "`" { end += 1 }
                let runCount = end - i
                if inlineCodeTicks == 0 {
                    inlineCodeTicks = runCount
                } else if inlineCodeTicks == runCount {
                    inlineCodeTicks = 0
                }
                output.append(contentsOf: chars[i..<end])
                i = end
                continue
            }

            if inlineCodeTicks > 0 {
                output.append(ch)
                i += 1
                continue
            }

            // Backslash-prefixed constructs.
            if ch == "\\", i + 1 < n {
                let next = chars[i + 1]
                if next == "\\" || next == "$" {
                    output.append(ch)
                    output.append(next)
                    i += 2
                    continue
                }
                if next == "(" {
                    if let closeIdx = findClosingBackslashDelimiter(in: chars, from: i + 2, closing: ")") {
                        let inner = String(chars[(i + 2)..<closeIdx])
                        if !inner.trimmingCharacters(in: .whitespaces).isEmpty {
                            let raw = String(chars[i..<(closeIdx + 2)])
                            output.append(register(raw, inner, false))
                            i = closeIdx + 2
                            continue
                        }
                    }
                }
                if next == "[" {
                    if let closeIdx = findClosingBackslashDelimiter(in: chars, from: i + 2, closing: "]") {
                        let inner = String(chars[(i + 2)..<closeIdx])
                        if !inner.trimmingCharacters(in: .whitespaces).isEmpty, looksLikeInlineBracketMath(inner) {
                            let raw = String(chars[i..<(closeIdx + 2)])
                            output.append(register(raw, inner, true))
                            i = closeIdx + 2
                            continue
                        }
                    }
                }
                output.append(ch)
                i += 1
                continue
            }

            // Dollar-delimited math (`$$...$$` or `$...$`).
            if ch == "$" {
                // Inline `$$...$$` on a single line.
                if i + 1 < n, chars[i + 1] == "$" {
                    if let closeIdx = findClosingDoubleDollar(in: chars, from: i + 2) {
                        let inner = String(chars[(i + 2)..<closeIdx])
                        if !inner.trimmingCharacters(in: .whitespaces).isEmpty {
                            let raw = String(chars[i..<(closeIdx + 2)])
                            output.append(register(raw, inner.trimmingCharacters(in: .whitespaces), true))
                            i = closeIdx + 2
                            continue
                        }
                    }
                    output.append("$$")
                    i += 2
                    continue
                }

                // Inline `$...$` with currency and shell-variable safety rules.
                let prevChar: Character? = i > 0 ? chars[i - 1] : nil
                let nextChar: Character? = i + 1 < n ? chars[i + 1] : nil
                let validOpen = nextChar != nil
                    && nextChar != "$"
                    && !isHorizontalSpace(nextChar!)
                    && !isASCIIAlphanumeric(prevChar)
                    && prevChar != "$"
                    && prevChar != "\\"

                if validOpen, let closeIdx = findClosingSingleDollar(in: chars, from: i + 1) {
                    let inner = String(chars[(i + 1)..<closeIdx])
                    let raw = String(chars[i...closeIdx])
                    output.append(register(raw, inner, false))
                    i = closeIdx + 1
                    continue
                }
            }

            output.append(ch)
            i += 1
        }
        return output
    }

    private static func findClosingBackslashDelimiter(
        in chars: [Character],
        from start: Int,
        closing: Character
    ) -> Int? {
        var j = start
        let n = chars.count
        while j + 1 < n {
            if chars[j] == "`" { return nil }
            if chars[j] == "\\" {
                if chars[j + 1] == closing {
                    return j
                }
                j += 2
                continue
            }
            j += 1
        }
        return nil
    }

    private static func findClosingDoubleDollar(in chars: [Character], from start: Int) -> Int? {
        var j = start
        let n = chars.count
        while j + 1 < n {
            if chars[j] == "`" { return nil }
            if chars[j] == "\\", j + 1 < n {
                j += 2
                continue
            }
            if chars[j] == "$", chars[j + 1] == "$" {
                return j
            }
            j += 1
        }
        return nil
    }

    /// Finds the closing `$` for an inline math span starting right after the
    /// opening `$`. Aborts if an unescaped `$` is encountered that is not a
    /// valid closer (e.g. `"$5 and $10"` or `"$50 in $O(N^2)$"`), or if a
    /// backtick is reached.
    private static func findClosingSingleDollar(in chars: [Character], from start: Int) -> Int? {
        var j = start
        let n = chars.count
        while j < n {
            let c = chars[j]
            if c == "`" { return nil }
            if c == "\\", j + 1 < n {
                j += 2
                continue
            }
            if c == "$" {
                guard j > start else { return nil }
                let prev = chars[j - 1]
                let after: Character? = j + 1 < n ? chars[j + 1] : nil
                if isHorizontalSpace(prev) || after == "$" || isASCIIAlphanumeric(after) {
                    return nil
                }
                return j
            }
            j += 1
        }
        return nil
    }

    /// Avoid mistaking Markdown-escaped brackets like `\[1\]` or `\[TODO\]`
    /// inline in prose for LaTeX display math.
    private static func looksLikeInlineBracketMath(_ inner: String) -> Bool {
        for ch in inner {
            if "\\^_=+-*/<>|{}".contains(ch) {
                return true
            }
        }
        return false
    }

    private static func isHorizontalSpace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t"
    }

    private static func isASCIIAlphanumeric(_ ch: Character?) -> Bool {
        guard let ch, ch.isASCII else { return false }
        return ch.isLetter || ch.isNumber
    }

    private static func isEscapedSuffix(_ s: String, suffixCount: Int) -> Bool {
        guard s.count > suffixCount else { return false }
        let idx = s.index(s.endIndex, offsetBy: -suffixCount)
        var slashes = 0
        var scan = idx
        while scan > s.startIndex {
            scan = s.index(before: scan)
            if s[scan] == "\\" {
                slashes += 1
            } else {
                break
            }
        }
        return slashes % 2 == 1
    }

    private static func pickSentinels(avoiding source: String) -> (Character, Character) {
        var code: UInt32 = 0xE000
        while code + 1 <= 0xF8FF {
            if let s1 = UnicodeScalar(code), let s2 = UnicodeScalar(code + 1) {
                let c1 = Character(s1)
                let c2 = Character(s2)
                if !source.contains(c1) && !source.contains(c2) {
                    return (c1, c2)
                }
            }
            code += 2
        }
        return ("\u{E000}", "\u{E001}")
    }
}

/// Converts a LaTeX math expression into an `AttributedString` with Unicode
/// math symbols and `ChatMathScriptAttribute` superscript/subscript runs,
/// preserving surrounding Markdown inline styling (such as bold or links).
enum ChatMathRenderer {
    static func render(_ expression: String, inheriting base: AttributeContainer) -> AttributedString {
        var parser = Parser(chars: Array(expression), base: base)
        let rendered = parser.parseSequence(stopAt: nil, script: nil, style: base, textMode: false)
        return trimmingOuterSpaces(rendered)
    }

    private static func trimmingOuterSpaces(_ attributed: AttributedString) -> AttributedString {
        let chars = attributed.characters
        var start = chars.startIndex
        while start < chars.endIndex, chars[start] == " " {
            start = chars.index(after: start)
        }
        var end = chars.endIndex
        while end > start {
            let prev = chars.index(before: end)
            if chars[prev] == " " {
                end = prev
            } else {
                break
            }
        }
        return AttributedString(attributed[start..<end])
    }

    private struct SequenceOutput {
        var out = AttributedString()
        var lastChar: Character?
        var pendingSpace = false

        mutating func emit(_ string: String, style: AttributeContainer, script: ChatMathScript?) {
            guard !string.isEmpty else { return }
            var runAttrs = style
            if let script {
                runAttrs[ChatMathScriptAttribute.self] = script
            }
            out.append(AttributedString(string, attributes: runAttrs))
            lastChar = string.last
        }

        mutating func append(_ attributed: AttributedString) {
            guard !attributed.characters.isEmpty else { return }
            out.append(attributed)
            lastChar = attributed.characters.last
        }

        mutating func flushSpace(before nextTokenFirst: Character?, style: AttributeContainer, script: ChatMathScript?) {
            guard pendingSpace else { return }
            pendingSpace = false
            guard let prev = lastChar, prev != " ", prev != "\n",
                prev != "(", prev != "[", prev != "{", prev != "⟨",
                prev != "⌊", prev != "⌈"
            else { return }
            if let next = nextTokenFirst,
                next == ")" || next == "]" || next == "}" || next == ","
                    || next == ";" || next == ":" || next == "." || next == "⟩"
                    || next == "⌋" || next == "⌉"
            {
                return
            }
            emit(" ", style: style, script: script)
        }
    }

    private struct Parser {
        let chars: [Character]
        let base: AttributeContainer
        var index: Int = 0

        mutating func parseSequence(
            stopAt closing: Character?,
            script: ChatMathScript?,
            style: AttributeContainer,
            textMode: Bool
        ) -> AttributedString {
            var state = SequenceOutput()

            while index < chars.count {
                let ch = chars[index]
                if let closing, ch == closing {
                    index += 1
                    break
                }

                if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                    if textMode {
                        state.emit(ch == "\n" ? "\n" : " ", style: style, script: script)
                    } else {
                        state.pendingSpace = true
                    }
                    index += 1
                    continue
                }

                if ch == "{" {
                    index += 1
                    let group = parseSequence(stopAt: "}", script: script, style: style, textMode: textMode)
                    if let firstChar = group.characters.first {
                        state.flushSpace(before: firstChar, style: style, script: script)
                    }
                    state.append(group)
                    continue
                }

                if ch == "}" {
                    index += 1
                    continue
                }

                if !textMode, ch == "^" || ch == "_" {
                    let targetScript: ChatMathScript = ch == "^" ? .superscript : .subscriptLevel
                    state.pendingSpace = false
                    index += 1
                    let arg = parseSingleArgument(script: script ?? targetScript, style: style, textMode: false)
                    state.append(arg)
                    continue
                }

                if ch == "\\" {
                    index += 1
                    if index >= chars.count {
                        state.flushSpace(before: "\\", style: style, script: script)
                        state.emit("\\", style: style, script: script)
                        break
                    }
                    let next = chars[index]
                    if !next.isLetter {
                        index += 1
                        handleSymbolEscape(next, script: script, style: style, state: &state)
                        continue
                    }

                    let nameStart = index
                    while index < chars.count, chars[index].isASCII, chars[index].isLetter {
                        index += 1
                    }
                    let command = String(chars[nameStart..<index])
                    handleCommand(command, script: script, style: style, state: &state)
                    continue
                }

                if !textMode, ch == "'" {
                    state.pendingSpace = false
                    var count = 0
                    while index < chars.count, chars[index] == "'" {
                        count += 1
                        index += 1
                    }
                    let primes = switch count {
                    case 1: "′"
                    case 2: "″"
                    case 3: "‴"
                    default: String(repeating: "′", count: count)
                    }
                    state.emit(primes, style: style, script: script)
                    continue
                }

                if !textMode, ch == "&" {
                    index += 1
                    let next = peekNextNonSpaceChar()
                    if next == "=" || next == "<" || next == ">" {
                        state.pendingSpace = true
                    } else {
                        state.pendingSpace = false
                        if state.lastChar != " " && state.lastChar != "\n" && state.lastChar != nil {
                            state.emit("  ", style: style, script: script)
                        }
                    }
                    continue
                }

                if !textMode, ch == "~" {
                    state.pendingSpace = false
                    state.emit(" ", style: style, script: script)
                    index += 1
                    continue
                }

                if !textMode, ch == "-" {
                    state.flushSpace(before: "−", style: style, script: script)
                    state.emit("−", style: style, script: script)
                    index += 1
                    continue
                }

                state.flushSpace(before: ch, style: style, script: script)
                state.emit(String(ch), style: style, script: script)
                index += 1
            }

            return state.out
        }

        private mutating func skipWhitespace() {
            while index < chars.count,
                chars[index] == " " || chars[index] == "\t" || chars[index] == "\n" || chars[index] == "\r"
            {
                index += 1
            }
        }

        private mutating func parseSingleArgument(
            script: ChatMathScript?,
            style: AttributeContainer,
            textMode: Bool
        ) -> AttributedString {
            skipWhitespace()
            guard index < chars.count else { return AttributedString() }
            let ch = chars[index]
            if ch == "{" {
                index += 1
                return parseSequence(stopAt: "}", script: script, style: style, textMode: textMode)
            }
            if ch == "\\" {
                let start = index
                index += 1
                if index < chars.count {
                    if chars[index].isASCII && chars[index].isLetter {
                        while index < chars.count, chars[index].isASCII, chars[index].isLetter {
                            index += 1
                        }
                    } else {
                        index += 1
                    }
                }
                let token = Array(chars[start..<index])
                var sub = Parser(chars: token, base: base)
                return sub.parseSequence(stopAt: nil, script: script, style: style, textMode: textMode)
            }
            index += 1
            var attrs = style
            if let script {
                attrs[ChatMathScriptAttribute.self] = script
            }
            let renderedChar = (!textMode && ch == "-") ? "−" : String(ch)
            return AttributedString(renderedChar, attributes: attrs)
        }

        private mutating func parseRawBracedArgument() -> String {
            skipWhitespace()
            guard index < chars.count else { return "" }
            if chars[index] != "{" {
                let ch = chars[index]
                index += 1
                return String(ch)
            }
            index += 1
            var depth = 1
            var result = ""
            while index < chars.count, depth > 0 {
                let ch = chars[index]
                index += 1
                if ch == "{" {
                    depth += 1
                    result.append(ch)
                } else if ch == "}" {
                    depth -= 1
                    if depth > 0 { result.append(ch) }
                } else {
                    result.append(ch)
                }
            }
            return result
        }

        private mutating func parseOptionalBracketArgument(
            script: ChatMathScript?,
            style: AttributeContainer
        ) -> AttributedString? {
            let saved = index
            skipWhitespace()
            guard index < chars.count, chars[index] == "[" else {
                index = saved
                return nil
            }
            index += 1
            return parseSequence(stopAt: "]", script: script, style: style, textMode: false)
        }

        private mutating func handleSymbolEscape(
            _ escaped: Character,
            script: ChatMathScript?,
            style: AttributeContainer,
            state: inout SequenceOutput
        ) {
            switch escaped {
            case "\\":
                state.pendingSpace = false
                if index < chars.count, chars[index] == "[" {
                    var scan = index + 1
                    while scan < chars.count, chars[scan] != "]" { scan += 1 }
                    if scan < chars.count { index = scan + 1 }
                }
                state.emit("\n", style: style, script: script)
            case "!":
                state.pendingSpace = false
            case ",", ";", ":", " ":
                state.pendingSpace = false
                state.emit(" ", style: style, script: script)
            case "{", "}", "$", "%", "#", "&", "_":
                state.flushSpace(before: escaped, style: style, script: script)
                state.emit(String(escaped), style: style, script: script)
            case "|":
                state.flushSpace(before: "‖", style: style, script: script)
                state.emit("‖", style: style, script: script)
            default:
                state.flushSpace(before: escaped, style: style, script: script)
                state.emit(String(escaped), style: style, script: script)
            }
        }

        private mutating func handleCommand(
            _ command: String,
            script: ChatMathScript?,
            style: AttributeContainer,
            state: inout SequenceOutput
        ) {
            switch command {
            case "frac", "tfrac", "dfrac", "cfrac":
                state.flushSpace(before: "(", style: style, script: script)
                let num = parseSingleArgument(script: script, style: style, textMode: false)
                let den = parseSingleArgument(script: script, style: style, textMode: false)
                let wrapNum = Self.needsFractionParens(String(num.characters))
                let wrapDen = Self.needsFractionParens(String(den.characters))
                if wrapNum { state.emit("(", style: style, script: script) }
                state.append(num)
                if wrapNum { state.emit(")", style: style, script: script) }
                state.emit("/", style: style, script: script)
                if wrapDen { state.emit("(", style: style, script: script) }
                state.append(den)
                if wrapDen { state.emit(")", style: style, script: script) }

            case "binom", "tbinom", "dbinom":
                state.flushSpace(before: "(", style: style, script: script)
                let nArg = parseSingleArgument(script: script, style: style, textMode: false)
                let kArg = parseSingleArgument(script: script, style: style, textMode: false)
                state.emit("(", style: style, script: script)
                state.append(nArg)
                state.emit(" choose ", style: style, script: script)
                state.append(kArg)
                state.emit(")", style: style, script: script)

            case "sqrt":
                state.flushSpace(before: "√", style: style, script: script)
                if let rootIdx = parseOptionalBracketArgument(script: script ?? .superscript, style: style) {
                    state.append(rootIdx)
                }
                let radicand = parseSingleArgument(script: script, style: style, textMode: false)
                let wrap = Self.needsRadicalParens(String(radicand.characters))
                state.emit("√", style: style, script: script)
                if wrap { state.emit("(", style: style, script: script) }
                state.append(radicand)
                if wrap { state.emit(")", style: style, script: script) }

            case "text", "textrm", "mathrm", "mathsf", "operatorname", "mbox", "hbox":
                let rendered = parseSingleArgument(script: script, style: style, textMode: true)
                if let first = rendered.characters.first {
                    state.flushSpace(before: first, style: style, script: script)
                }
                state.append(rendered)

            case "mathbf", "textbf", "boldsymbol", "bm":
                var boldStyle = style
                var intent = boldStyle.inlinePresentationIntent ?? []
                intent.insert(.stronglyEmphasized)
                boldStyle.inlinePresentationIntent = intent
                let rendered = parseSingleArgument(script: script, style: boldStyle, textMode: command == "textbf")
                if let first = rendered.characters.first {
                    state.flushSpace(before: first, style: style, script: script)
                }
                state.append(rendered)

            case "mathit", "textit", "emph", "mathcal", "mathscr", "mathfrak":
                var emStyle = style
                var intent = emStyle.inlinePresentationIntent ?? []
                intent.insert(.emphasized)
                emStyle.inlinePresentationIntent = intent
                let rendered = parseSingleArgument(
                    script: script,
                    style: emStyle,
                    textMode: command == "textit" || command == "emph")
                if let first = rendered.characters.first {
                    state.flushSpace(before: first, style: style, script: script)
                }
                state.append(rendered)

            case "mathtt", "texttt":
                var codeStyle = style
                var intent = codeStyle.inlinePresentationIntent ?? []
                intent.insert(.code)
                codeStyle.inlinePresentationIntent = intent
                let rendered = parseSingleArgument(script: script, style: codeStyle, textMode: true)
                if let first = rendered.characters.first {
                    state.flushSpace(before: first, style: style, script: script)
                }
                state.append(rendered)

            case "mathbb":
                let raw = parseRawBracedArgument()
                let mapped = String(raw.map { Self.blackboardBold[$0] ?? $0 })
                if let first = mapped.first {
                    state.flushSpace(before: first, style: style, script: script)
                }
                state.emit(mapped, style: style, script: script)

            case "bar", "overline", "hat", "widehat", "tilde", "widetilde", "vec", "dot", "ddot":
                let combining: String = switch command {
                case "bar", "overline": "\u{0304}"
                case "hat", "widehat": "\u{0302}"
                case "tilde", "widetilde": "\u{0303}"
                case "vec": "\u{20D7}"
                case "dot": "\u{0307}"
                default: "\u{0308}"
                }
                let inner = parseSingleArgument(script: script, style: style, textMode: false)
                if let first = inner.characters.first {
                    state.flushSpace(before: first, style: style, script: script)
                }
                if inner.characters.count == 1 {
                    var combined = inner
                    var attrs = style
                    if let script { attrs[ChatMathScriptAttribute.self] = script }
                    combined.append(AttributedString(combining, attributes: attrs))
                    state.append(combined)
                } else {
                    state.append(inner)
                }

            case "left", "right", "middle":
                skipWhitespace()
                if index < chars.count, chars[index] == "." {
                    index += 1
                    return
                }
                if command == "left" {
                    state.flushSpace(before: "(", style: style, script: script)
                } else {
                    state.pendingSpace = false
                }

            case "big", "Big", "bigg", "Bigg",
                "bigl", "bigr", "Bigl", "Bigr", "biggl", "biggr", "Biggl", "Biggr",
                "displaystyle", "textstyle", "scriptstyle", "scriptscriptstyle",
                "limits", "nolimits", "nonumber", "notag", "noindent":
                return

            case "begin":
                let env = parseRawBracedArgument()
                if env == "cases" {
                    state.flushSpace(before: "{", style: style, script: script)
                    state.emit("{ ", style: style, script: script)
                } else if env == "pmatrix" {
                    state.flushSpace(before: "(", style: style, script: script)
                    state.emit("(", style: style, script: script)
                } else if env == "bmatrix" {
                    state.flushSpace(before: "[", style: style, script: script)
                    state.emit("[", style: style, script: script)
                } else if env == "vmatrix" {
                    state.flushSpace(before: "|", style: style, script: script)
                    state.emit("|", style: style, script: script)
                }

            case "end":
                let env = parseRawBracedArgument()
                state.pendingSpace = false
                if env == "pmatrix" {
                    state.emit(")", style: style, script: script)
                } else if env == "bmatrix" {
                    state.emit("]", style: style, script: script)
                } else if env == "vmatrix" {
                    state.emit("|", style: style, script: script)
                }

            case "tag":
                let tagArg = parseSingleArgument(script: script, style: style, textMode: true)
                state.pendingSpace = false
                state.emit("  (", style: style, script: script)
                state.append(tagArg)
                state.emit(")", style: style, script: script)

            case "label", "color":
                _ = parseRawBracedArgument()

            case "phantom", "hphantom", "vphantom":
                _ = parseRawBracedArgument()
                state.emit(" ", style: style, script: script)

            case "pmod":
                let modArg = parseSingleArgument(script: script, style: style, textMode: false)
                state.pendingSpace = false
                state.emit(" (mod ", style: style, script: script)
                state.append(modArg)
                state.emit(")", style: style, script: script)

            case "quad":
                state.pendingSpace = false
                state.emit("  ", style: style, script: script)

            case "qquad":
                state.pendingSpace = false
                state.emit("   ", style: style, script: script)

            case "enspace", "thinspace", "medspace", "thickspace", "space":
                state.pendingSpace = false
                state.emit(" ", style: style, script: script)

            case "not":
                skipWhitespace()
                if index < chars.count, chars[index] == "\\" {
                    index += 1
                    let start = index
                    while index < chars.count, chars[index].isASCII, chars[index].isLetter {
                        index += 1
                    }
                    let negated = String(chars[start..<index])
                    let symbol: String = switch negated {
                    case "in": "∉"
                    case "subset": "⊄"
                    case "subseteq": "⊈"
                    case "equiv": "≢"
                    case "approx": "≉"
                    case "sim": "≁"
                    case "le", "leq": "≰"
                    case "ge", "geq": "≱"
                    default: "≠"
                    }
                    emitSpacedBinary(symbol, script: script, style: style, state: &state)
                } else if index < chars.count, chars[index] == "=" {
                    index += 1
                    emitSpacedBinary("≠", script: script, style: style, state: &state)
                } else {
                    state.flushSpace(before: "¬", style: style, script: script)
                    state.emit("¬", style: style, script: script)
                }

            default:
                if let binary = Self.binaryOperators[command] {
                    emitSpacedBinary(binary, script: script, style: style, state: &state)
                } else if let symbol = Self.symbols[command] {
                    state.flushSpace(before: symbol.first, style: style, script: script)
                    state.emit(symbol, style: style, script: script)
                } else if let fn = Self.namedFunctions[command] {
                    state.flushSpace(before: fn.first, style: style, script: script)
                    state.emit(fn, style: style, script: script)
                    if let next = peekNextNonSpaceChar(),
                        next.isLetter || next.isNumber || next == "\\"
                    {
                        state.pendingSpace = true
                    }
                } else {
                    state.flushSpace(before: command.first, style: style, script: script)
                    state.emit(command, style: style, script: script)
                }
            }
        }

        private mutating func emitSpacedBinary(
            _ symbol: String,
            script: ChatMathScript?,
            style: AttributeContainer,
            state: inout SequenceOutput
        ) {
            if script == nil {
                if let prev = state.lastChar, prev != " ", prev != "\n", prev != "(", prev != "[", prev != "{" {
                    state.emit(" ", style: style, script: nil)
                }
                state.pendingSpace = false
                state.emit(symbol, style: style, script: nil)
                if let next = peekNextNonSpaceChar(),
                    next != ")", next != "]", next != "}", next != ",", next != ".", next != ";", next != ":"
                {
                    state.pendingSpace = true
                }
            } else {
                state.pendingSpace = false
                state.emit(symbol, style: style, script: script)
            }
        }

        private func peekNextNonSpaceChar() -> Character? {
            var j = index
            while j < chars.count, chars[j] == " " || chars[j] == "\t" {
                j += 1
            }
            return j < chars.count ? chars[j] : nil
        }

        private static func needsFractionParens(_ plain: String) -> Bool {
            let trimmed = plain.trimmingCharacters(in: .whitespaces)
            guard trimmed.count > 1 else { return false }
            if isWrappedInBalancedParens(trimmed) { return false }
            var depth = 0
            for ch in trimmed {
                if ch == "(" || ch == "[" || ch == "{" {
                    depth += 1
                } else if ch == ")" || ch == "]" || ch == "}" {
                    depth = max(0, depth - 1)
                } else if depth == 0,
                    ch == "+" || ch == "−" || ch == "-" || ch == " " || ch == "/" || ch == "×" || ch == "·" || ch == "="
                {
                    return true
                }
            }
            return false
        }

        private static func needsRadicalParens(_ plain: String) -> Bool {
            let trimmed = plain.trimmingCharacters(in: .whitespaces)
            guard trimmed.count > 1 else { return false }
            if isWrappedInBalancedParens(trimmed) { return false }
            if trimmed.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
            return true
        }

        private static func isWrappedInBalancedParens(_ s: String) -> Bool {
            guard s.first == "(", s.last == ")" else { return false }
            var depth = 0
            for (idx, ch) in s.enumerated() {
                if ch == "(" { depth += 1 }
                else if ch == ")" {
                    depth -= 1
                    if depth == 0 && idx < s.count - 1 { return false }
                }
            }
            return depth == 0
        }

        private static let blackboardBold: [Character: Character] = [
            "A": "𝔸", "B": "𝔹", "C": "ℂ", "D": "𝔻", "E": "𝔼", "F": "𝔽", "G": "𝔾",
            "H": "ℍ", "I": "𝕀", "J": "𝕁", "K": "𝕂", "L": "𝕃", "M": "𝕄", "N": "ℕ",
            "O": "𝕆", "P": "ℙ", "Q": "ℚ", "R": "ℝ", "S": "𝕊", "T": "𝕋", "U": "𝕌",
            "V": "𝕍", "W": "𝕎", "X": "𝕏", "Y": "𝕐", "Z": "ℤ", "1": "𝟙",
        ]

        private static let binaryOperators: [String: String] = [
            "times": "×",
            "cdot": "·",
            "div": "÷",
            "pm": "±",
            "mp": "∓",
            "le": "≤",
            "leq": "≤",
            "leqslant": "≤",
            "ge": "≥",
            "geq": "≥",
            "geqslant": "≥",
            "ll": "≪",
            "gg": "≫",
            "ne": "≠",
            "neq": "≠",
            "approx": "≈",
            "equiv": "≡",
            "sim": "∼",
            "simeq": "≃",
            "cong": "≅",
            "propto": "∝",
            "asymp": "≍",
            "doteq": "≐",
            "triangleq": "≜",
            "in": "∈",
            "notin": "∉",
            "ni": "∋",
            "subset": "⊂",
            "subseteq": "⊆",
            "supset": "⊃",
            "supseteq": "⊇",
            "cup": "∪",
            "cap": "∩",
            "setminus": "∖",
            "oplus": "⊕",
            "otimes": "⊗",
            "odot": "⊙",
            "circ": "∘",
            "bullet": "•",
            "star": "⋆",
            "ast": "∗",
            "wedge": "∧",
            "land": "∧",
            "vee": "∨",
            "lor": "∨",
            "to": "→",
            "rightarrow": "→",
            "longrightarrow": "⟶",
            "leftarrow": "←",
            "gets": "←",
            "longleftarrow": "⟵",
            "leftrightarrow": "↔",
            "longleftrightarrow": "⟷",
            "Rightarrow": "⇒",
            "implies": "⇒",
            "Leftarrow": "⇐",
            "Leftrightarrow": "⇔",
            "iff": "⇔",
            "mapsto": "↦",
            "longmapsto": "⟼",
            "mid": "|",
            "parallel": "∥",
            "perp": "⊥",
            "prec": "≺",
            "preceq": "⪯",
            "succ": "≻",
            "succeq": "⪰",
            "bmod": "mod",
        ]

        private static let symbols: [String: String] = [
            // Lowercase Greek.
            "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ",
            "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
            "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ",
            "varkappa": "ϰ", "lambda": "λ", "mu": "μ", "nu": "ν",
            "xi": "ξ", "omicron": "ο", "pi": "π", "varpi": "ϖ",
            "rho": "ρ", "varrho": "ϱ", "sigma": "σ", "varsigma": "ς",
            "tau": "τ", "upsilon": "υ", "phi": "ϕ", "varphi": "φ",
            "chi": "χ", "psi": "ψ", "omega": "ω",
            // Uppercase Greek.
            "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ",
            "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ",
            "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
            // Constants, calculus, logic, set & misc symbols.
            "infty": "∞", "partial": "∂", "nabla": "∇", "ell": "ℓ",
            "hbar": "ℏ", "Re": "ℜ", "Im": "ℑ", "wp": "℘", "aleph": "ℵ",
            "emptyset": "∅", "varnothing": "∅",
            "forall": "∀", "exists": "∃", "nexists": "∄",
            "neg": "¬", "lnot": "¬",
            "top": "⊤", "bot": "⊥", "dagger": "†", "ddagger": "‡",
            "prime": "′", "angle": "∠", "triangle": "△", "square": "□",
            "checkmark": "✓", "therefore": "∴", "because": "∵",
            "uparrow": "↑", "downarrow": "↓", "updownarrow": "↕",
            "Uparrow": "⇑", "Downarrow": "⇓",
            // Big operators.
            "sum": "∑", "prod": "∏", "coprod": "∐",
            "int": "∫", "iint": "∬", "iiint": "∭", "oint": "∮",
            "bigcup": "⋃", "bigcap": "⋂", "bigoplus": "⨁", "bigotimes": "⨂",
            "bigvee": "⋁", "bigwedge": "⋀",
            // Delimiters and dots.
            "langle": "⟨", "rangle": "⟩",
            "lfloor": "⌊", "rfloor": "⌋",
            "lceil": "⌈", "rceil": "⌉",
            "lvert": "|", "rvert": "|", "lVert": "‖", "rVert": "‖",
            "dots": "…", "ldots": "…", "cdots": "⋯", "vdots": "⋮", "ddots": "⋱",
            "colon": ":",
            "backslash": "\\",
        ]

        private static let namedFunctions: [String: String] = [
            "log": "log", "ln": "ln", "lg": "lg", "exp": "exp",
            "sin": "sin", "cos": "cos", "tan": "tan",
            "cot": "cot", "sec": "sec", "csc": "csc",
            "arcsin": "arcsin", "arccos": "arccos", "arctan": "arctan",
            "sinh": "sinh", "cosh": "cosh", "tanh": "tanh", "coth": "coth",
            "lim": "lim", "limsup": "lim sup", "liminf": "lim inf",
            "sup": "sup", "inf": "inf", "max": "max", "min": "min",
            "arg": "arg", "argmax": "arg max", "argmin": "arg min",
            "det": "det", "dim": "dim", "gcd": "gcd", "lcm": "lcm",
            "Pr": "Pr", "deg": "deg", "ker": "ker", "hom": "hom",
            "rank": "rank", "tr": "tr", "Var": "Var", "Cov": "Cov",
            "poly": "poly", "polylog": "polylog", "mod": "mod",
        ]
    }
}
