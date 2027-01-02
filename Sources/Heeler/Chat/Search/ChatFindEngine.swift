import Foundation

/// One match located by `ChatFindEngine` inside a `ChatRow` or `ChatEntry`.
struct ChatFindMatch: Identifiable, Equatable, Sendable {
    enum Field: String, Equatable, Sendable {
        case message
        case reasoning
        case toolTitle
        case toolOutput
        case code
        case plan
        case question
        case notice
        case divider
    }

    let id: Int
    let rowID: ChatRowID
    let entryID: ChatEntryID?
    let matchIndex: Int
    let field: Field
    /// UTF-16 offset and length inside the matched field string.
    let utf16Offset: Int
    let utf16Length: Int
    /// Centered, whitespace-normalized excerpt containing the matched text.
    let snippet: String
    /// UTF-16 range inside `snippet` corresponding to the matched substring.
    let snippetHighlight: Range<Int>

    /// Builds an `AttributedString` for UI display with the match range bolded.
    func attributedSnippet() -> AttributedString {
        Self.attributedSnippet(snippet, highlight: snippetHighlight)
    }

    static func attributedSnippet(_ snippet: String, highlight: Range<Int>) -> AttributedString {
        var attributed = AttributedString(snippet)
        let utf16 = snippet.utf16
        let start = min(max(0, highlight.lowerBound), utf16.count)
        let end = min(max(start, highlight.upperBound), utf16.count)
        guard start < end,
            let strStart = String.Index(utf16.index(utf16.startIndex, offsetBy: start), within: snippet),
            let strEnd = String.Index(utf16.index(utf16.startIndex, offsetBy: end), within: snippet),
            let attrStart = AttributedString.Index(strStart, within: attributed),
            let attrEnd = AttributedString.Index(strEnd, within: attributed)
        else { return attributed }
        attributed[attrStart..<attrEnd].inlinePresentationIntent = .stronglyEmphasized
        return attributed
    }
}

struct ChatFindResult: Equatable, Sendable {
    let query: String
    let matches: [ChatFindMatch]
    let isTruncated: Bool
    let matchingRowIDs: Set<ChatRowID>

    static let empty = ChatFindResult(query: "", matches: [], isTruncated: false, matchingRowIDs: [])

    func matches(in rowID: ChatRowID) -> [ChatFindMatch] {
        guard matchingRowIDs.contains(rowID) else { return [] }
        return matches.filter { $0.rowID == rowID }
    }
}

/// Pure, bounded, case-insensitive in-conversation search across `ChatRow` and
/// `ChatEntry` text, tool outputs, and code blocks. Uses a UTF-8 byte scan when
/// both query and text are pure ASCII and falls back to locale-neutral Unicode
/// folding otherwise.
enum ChatFindEngine {
    static let defaultMaxMatches = 500
    static let defaultSnippetRadius = 48

    static func search(
        query: String,
        in rows: [ChatRow],
        maxMatches: Int = defaultMaxMatches,
        snippetRadius: Int = defaultSnippetRadius
    ) -> ChatFindResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxMatches > 0 else { return .empty }
        let compiled = CompiledNeedle(trimmed)
        var matches: [ChatFindMatch] = []
        var matchingRowIDs: Set<ChatRowID> = []
        var isTruncated = false

        for row in rows {
            let entryID: ChatEntryID? =
                if case .entry(let id) = row.id { id } else { nil }
            var rowMatchIndex = 0
            let shouldContinue = scanSegments(of: row) { field, text in
                guard !text.isEmpty else { return true }
                return scan(
                    text: text,
                    needle: compiled,
                    rowID: row.id,
                    entryID: entryID,
                    field: field,
                    snippetRadius: snippetRadius,
                    maxMatches: maxMatches,
                    rowMatchIndex: &rowMatchIndex,
                    matches: &matches,
                    matchingRowIDs: &matchingRowIDs,
                    isTruncated: &isTruncated)
            }
            if !shouldContinue { break }
        }

        return ChatFindResult(
            query: trimmed,
            matches: matches,
            isTruncated: isTruncated,
            matchingRowIDs: matchingRowIDs)
    }

    static func search(
        query: String,
        in entries: [ChatEntry],
        maxMatches: Int = defaultMaxMatches,
        snippetRadius: Int = defaultSnippetRadius
    ) -> ChatFindResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxMatches > 0 else { return .empty }
        let compiled = CompiledNeedle(trimmed)
        var matches: [ChatFindMatch] = []
        var matchingRowIDs: Set<ChatRowID> = []
        var isTruncated = false

        for entry in entries {
            let rowID = ChatRowID.entry(entry.id)
            var rowMatchIndex = 0
            let shouldContinue = scanSegments(of: entry) { field, text in
                guard !text.isEmpty else { return true }
                return scan(
                    text: text,
                    needle: compiled,
                    rowID: rowID,
                    entryID: entry.id,
                    field: field,
                    snippetRadius: snippetRadius,
                    maxMatches: maxMatches,
                    rowMatchIndex: &rowMatchIndex,
                    matches: &matches,
                    matchingRowIDs: &matchingRowIDs,
                    isTruncated: &isTruncated)
            }
            if !shouldContinue { break }
        }

        return ChatFindResult(
            query: trimmed,
            matches: matches,
            isTruncated: isTruncated,
            matchingRowIDs: matchingRowIDs)
    }

    /// Fast raw-byte ASCII case-insensitive substring check used by
    /// `CrossTranscriptSearchService` to skip non-matching cached JSON files
    /// before invoking `JSONDecoder`. Bypasses rejection whenever the query
    /// contains non-safe ASCII bytes or the payload contains any non-ASCII byte
    /// (`>= 0x80`) or `\u` JSON escape, preserving diacritic-insensitive matches.
    static func mayContainASCII(query: String, in rawData: Data) -> Bool {
        let utf8 = query.utf8
        guard !utf8.isEmpty, utf8.allSatisfy(isSafeJSONPrefilterByte) else { return true }
        let needle = utf8.map(asciiLower)
        return rawData.withUnsafeBytes { buffer in
            guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return false }
            let haystack = UnsafeBufferPointer(start: base, count: buffer.count)
            for i in 0..<haystack.count {
                let byte = haystack[i]
                if byte >= 0x80 { return true }
                if byte == 0x5C, i + 1 < haystack.count, haystack[i + 1] == 0x75 { return true }
            }
            return findLowercasedASCII(needle: needle, in: haystack, from: 0) != nil
        }
    }

    // Only ASCII bytes that JSONEncoder never escapes (`A-Z`, `a-z`, `0-9`, space, `_`, `.`, `-`).
    private static func isSafeJSONPrefilterByte(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x20 || byte == 0x5F || byte == 0x2E || byte == 0x2D
    }

    @inline(__always)
    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
    }

    private struct CompiledNeedle: Sendable {
        let query: String
        let lowerASCII: [UInt8]?

        init(_ query: String) {
            self.query = query
            if query.utf8.allSatisfy({ $0 < 0x80 }) {
                self.lowerASCII = query.utf8.map(asciiLower)
            } else {
                self.lowerASCII = nil
            }
        }
    }

    private static func findLowercasedASCII(
        needle: [UInt8],
        in haystack: UnsafeBufferPointer<UInt8>,
        from start: Int
    ) -> Int? {
        let nCount = needle.count
        let hCount = haystack.count
        guard nCount > 0, start >= 0, hCount - start >= nCount else { return nil }
        let first = needle[0]
        let limit = hCount - nCount
        var i = start
        while i <= limit {
            if asciiLower(haystack[i]) == first {
                var matched = true
                var j = 1
                while j < nCount {
                    if asciiLower(haystack[i + j]) != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched { return i }
            }
            i += 1
        }
        return nil
    }

    private static func scan(
        text: String,
        needle: CompiledNeedle,
        rowID: ChatRowID,
        entryID: ChatEntryID?,
        field: ChatFindMatch.Field,
        snippetRadius: Int,
        maxMatches: Int,
        rowMatchIndex: inout Int,
        matches: inout [ChatFindMatch],
        matchingRowIDs: inout Set<ChatRowID>,
        isTruncated: inout Bool
    ) -> Bool {
        if let asciiNeedle = needle.lowerASCII, text.utf8.allSatisfy({ $0 < 0x80 }) {
            return scanASCII(
                text: text,
                needle: asciiNeedle,
                rowID: rowID,
                entryID: entryID,
                field: field,
                snippetRadius: snippetRadius,
                maxMatches: maxMatches,
                rowMatchIndex: &rowMatchIndex,
                matches: &matches,
                matchingRowIDs: &matchingRowIDs,
                isTruncated: &isTruncated)
        }
        var searchStart = text.startIndex
        var lastUTF16Index = text.utf16.startIndex
        var lastUTF16Offset = 0
        while searchStart < text.endIndex {
            guard let range = text.range(
                of: needle.query,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchStart..<text.endIndex),
                !range.isEmpty
            else { break }
            if matches.count >= maxMatches {
                isTruncated = true
                return false
            }
            lastUTF16Offset += text.utf16.distance(from: lastUTF16Index, to: range.lowerBound)
            let utf16Offset = lastUTF16Offset
            let utf16Length = text.utf16.distance(from: range.lowerBound, to: range.upperBound)
            lastUTF16Offset += utf16Length
            lastUTF16Index = range.upperBound
            let (snippet, highlight) = makeSnippet(in: text, matchRange: range, radius: snippetRadius)
            matches.append(
                ChatFindMatch(
                    id: matches.count,
                    rowID: rowID,
                    entryID: entryID,
                    matchIndex: rowMatchIndex,
                    field: field,
                    utf16Offset: utf16Offset,
                    utf16Length: utf16Length,
                    snippet: snippet,
                    snippetHighlight: highlight))
            matchingRowIDs.insert(rowID)
            rowMatchIndex += 1
            searchStart = range.upperBound
        }
        return true
    }

    private static func scanASCII(
        text: String,
        needle: [UInt8],
        rowID: ChatRowID,
        entryID: ChatEntryID?,
        field: ChatFindMatch.Field,
        snippetRadius: Int,
        maxMatches: Int,
        rowMatchIndex: inout Int,
        matches: inout [ChatFindMatch],
        matchingRowIDs: inout Set<ChatRowID>,
        isTruncated: inout Bool
    ) -> Bool {
        let nCount = needle.count
        guard nCount > 0 else { return true }
        var offsets: [Int] = []
        var foundOverflow = false
        let remainingBudget = maxMatches - matches.count
        var copy = text
        copy.withUTF8 { buffer in
            var cursor = 0
            while let hit = findLowercasedASCII(needle: needle, in: buffer, from: cursor) {
                if offsets.count >= remainingBudget {
                    foundOverflow = true
                    return
                }
                offsets.append(hit)
                cursor = hit + nCount
            }
        }
        guard !offsets.isEmpty else {
            if foundOverflow {
                isTruncated = true
                return false
            }
            return true
        }
        let utf8 = text.utf8
        let utf16 = text.utf16
        var lastByteOffset = 0
        var lastUTF8Index = utf8.startIndex
        var lastUTF16Offset = 0
        var lastUTF16Index = utf16.startIndex
        for byteOffset in offsets {
            let lowerUTF8 = utf8.index(lastUTF8Index, offsetBy: byteOffset - lastByteOffset)
            let upperUTF8 = utf8.index(lowerUTF8, offsetBy: nCount)
            lastByteOffset = byteOffset + nCount
            lastUTF8Index = upperUTF8
            guard let lower = String.Index(lowerUTF8, within: text),
                let upper = String.Index(upperUTF8, within: text)
            else { continue }
            lastUTF16Offset += utf16.distance(from: lastUTF16Index, to: lower)
            let utf16Offset = lastUTF16Offset
            let utf16Length = utf16.distance(from: lower, to: upper)
            lastUTF16Offset += utf16Length
            lastUTF16Index = upper
            let (snippet, highlight) = makeSnippet(in: text, matchRange: lower..<upper, radius: snippetRadius)
            matches.append(
                ChatFindMatch(
                    id: matches.count,
                    rowID: rowID,
                    entryID: entryID,
                    matchIndex: rowMatchIndex,
                    field: field,
                    utf16Offset: utf16Offset,
                    utf16Length: utf16Length,
                    snippet: snippet,
                    snippetHighlight: highlight))
            matchingRowIDs.insert(rowID)
            rowMatchIndex += 1
        }
        if foundOverflow {
            isTruncated = true
            return false
        }
        return true
    }

    /// Extracts a single-line excerpt around `matchRange` snapped to grapheme
    /// cluster (`Character`) boundaries so emoji sequences and combining marks are never split.
    static func makeSnippet(
        in text: String,
        matchRange: Range<String.Index>,
        radius: Int = defaultSnippetRadius
    ) -> (snippet: String, highlight: Range<Int>) {
        let clampedRadius = max(4, radius)
        let matchStart = matchRange.lowerBound
        let matchEnd = matchRange.upperBound
        let anchorStart = matchStart.samePosition(in: text)
            ?? (matchStart < text.endIndex ? text.rangeOfComposedCharacterSequence(at: matchStart).lowerBound : text.endIndex)
        let anchorEnd = matchEnd.samePosition(in: text)
            ?? (matchEnd < text.endIndex ? text.rangeOfComposedCharacterSequence(at: matchEnd).upperBound : text.endIndex)

        let windowStart = text.index(anchorStart, offsetBy: -clampedRadius, limitedBy: text.startIndex)
            ?? text.startIndex
        let windowEnd = text.index(anchorEnd, offsetBy: clampedRadius, limitedBy: text.endIndex)
            ?? text.endIndex

        func normalize(_ slice: Substring) -> String {
            var out = ""
            out.reserveCapacity(slice.utf8.count)
            var lastWasSpace = false
            for character in slice {
                if character.isWhitespace {
                    if !lastWasSpace {
                        out.append(" ")
                        lastWasSpace = true
                    }
                } else {
                    out.append(character)
                    lastWasSpace = false
                }
            }
            return out
        }

        let hasLeadingEllipsis = windowStart > text.startIndex
        let hasTrailingEllipsis = windowEnd < text.endIndex
        let prefixRaw = normalize(text[windowStart..<matchStart])
        let matchedRaw = normalize(text[matchStart..<matchEnd])
        let suffixRaw = normalize(text[matchEnd..<windowEnd])

        let prefix = (hasLeadingEllipsis ? "…" : "") + (hasLeadingEllipsis ? prefixRaw : trimLeadingSpaces(prefixRaw))
        let suffix = (hasTrailingEllipsis ? suffixRaw : trimTrailingSpaces(suffixRaw)) + (hasTrailingEllipsis ? "…" : "")
        let snippet = prefix + matchedRaw + suffix
        let startUTF16 = prefix.utf16.count
        let endUTF16 = startUTF16 + matchedRaw.utf16.count
        return (snippet, startUTF16..<endUTF16)
    }

    private static func trimLeadingSpaces(_ s: String) -> String {
        guard let firstNonSpace = s.firstIndex(where: { $0 != " " }) else { return "" }
        return String(s[firstNonSpace...])
    }

    private static func trimTrailingSpaces(_ s: String) -> String {
        guard let lastNonSpace = s.lastIndex(where: { $0 != " " }) else { return "" }
        return String(s[...lastNonSpace])
    }

    // MARK: Segment Walkers

    private static func scanSegments(of row: ChatRow, visit: (ChatFindMatch.Field, String) -> Bool) -> Bool {
        switch row.content {
        case .user(let message):
            if !visit(.message, message.displayText) { return false }
            for label in message.attachmentLabels {
                if !visit(.message, label) { return false }
            }
            return true
        case .assistant(let source, let blocks):
            if blocks.isEmpty {
                return visit(.message, source)
            }
            for block in blocks {
                let field: ChatFindMatch.Field =
                    switch block.kind {
                    case .code: .code
                    default: .message
                    }
                if let table = block.table {
                    for tableRow in table.rows {
                        let line = tableRow.map { String($0.characters) }.joined(separator: " | ")
                        if !visit(.message, line) { return false }
                    }
                } else if !visit(field, block.text) {
                    return false
                }
            }
            return true
        case .reasoning(let reasoning):
            return visit(.reasoning, reasoning.text)
        case .tool(let tool):
            return scanTool(tool, visit: visit)
        case .plan(let plan, _):
            if !visit(.plan, plan.text) { return false }
            if let note = plan.note { return visit(.plan, note) }
            return true
        case .questions(let questions):
            return scanQuestions(questions, visit: visit)
        case .notice(let notice):
            if !visit(.notice, notice.title) { return false }
            if let detail = notice.detail, !visit(.notice, detail) { return false }
            if let raw = notice.rawDetail, raw != notice.detail, !visit(.notice, raw) { return false }
            return scanQuestions(notice.questions, visit: visit)
        case .divider(let divider):
            return divider.detail.map { visit(.divider, $0) } ?? true
        case .pending(let echo):
            return visit(.message, echo.text)
        case .turnHeader(let header):
            return header.liveStep.map { visit(.notice, $0) } ?? true
        case .toolGroup(let group):
            return visit(.toolTitle, group.summary)
        case .olderHistory:
            return true
        }
    }

    private static func scanSegments(of entry: ChatEntry, visit: (ChatFindMatch.Field, String) -> Bool) -> Bool {
        switch entry.content {
        case .user(let message):
            if !visit(.message, message.displayText) { return false }
            for label in message.attachmentLabels {
                if !visit(.message, label) { return false }
            }
            return true
        case .assistant(let message):
            return scanAssistantMarkdownText(message.text, visit: visit)
        case .reasoning(let reasoning):
            return visit(.reasoning, reasoning.text)
        case .tool(let tool):
            return scanTool(tool, visit: visit)
        case .plan(let plan):
            if !visit(.plan, plan.text) { return false }
            if let note = plan.note { return visit(.plan, note) }
            return true
        case .questions(let set):
            return scanQuestions(set.questions, visit: visit)
        case .notice(let notice):
            if !visit(.notice, notice.title) { return false }
            if let detail = notice.detail, !visit(.notice, detail) { return false }
            if let raw = notice.rawDetail, raw != notice.detail, !visit(.notice, raw) { return false }
            return scanQuestions(notice.questions, visit: visit)
        case .divider(let divider):
            return divider.detail.map { visit(.divider, $0) } ?? true
        }
    }

    /// Splits raw assistant Markdown by triple-backtick fences so entry-level
    /// searches tag code blocks as `.code` without invoking the full Markdown parser.
    private static func scanAssistantMarkdownText(
        _ text: String,
        visit: (ChatFindMatch.Field, String) -> Bool
    ) -> Bool {
        guard text.contains("```") else { return visit(.message, text) }
        var inCodeFence = false
        var segmentStart = text.startIndex
        var cursor = text.startIndex
        while cursor < text.endIndex {
            let lineEnd = text[cursor...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[cursor..<lineEnd]
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("```") {
                if !inCodeFence,
                    let afterOpen = trimmed.index(trimmed.startIndex, offsetBy: 3, limitedBy: trimmed.endIndex),
                    trimmed[afterOpen...].contains("```")
                {
                    if segmentStart < cursor {
                        if !visit(.message, String(text[segmentStart..<cursor])) { return false }
                    }
                    if !scanInlineCodeFenceLine(line, visit: visit) { return false }
                    let nextLine = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
                    segmentStart = nextLine
                    cursor = nextLine
                    continue
                }
                if segmentStart < cursor {
                    let slice = String(text[segmentStart..<cursor])
                    if !visit(inCodeFence ? .code : .message, slice) { return false }
                }
                inCodeFence.toggle()
                let nextLine = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
                segmentStart = nextLine
                cursor = nextLine
                continue
            }
            if !inCodeFence, line.contains("```") {
                if segmentStart < cursor {
                    if !visit(.message, String(text[segmentStart..<cursor])) { return false }
                }
                if !scanInlineCodeFenceLine(line, visit: visit) { return false }
                let nextLine = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
                segmentStart = nextLine
                cursor = nextLine
                continue
            }
            cursor = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        if segmentStart < text.endIndex {
            return visit(inCodeFence ? .code : .message, String(text[segmentStart...]))
        }
        return true
    }

    private static func scanInlineCodeFenceLine(
        _ line: Substring,
        visit: (ChatFindMatch.Field, String) -> Bool
    ) -> Bool {
        var pos = line.startIndex
        while pos < line.endIndex {
            guard let open = line[pos...].range(of: "```") else {
                return visit(.message, String(line[pos...]))
            }
            if pos < open.lowerBound {
                if !visit(.message, String(line[pos..<open.lowerBound])) { return false }
            }
            guard let close = line[open.upperBound...].range(of: "```") else {
                return visit(.message, String(line[open.lowerBound...]))
            }
            if open.upperBound < close.lowerBound {
                if !visit(.code, String(line[open.upperBound..<close.lowerBound])) { return false }
            }
            pos = close.upperBound
        }
        return true
    }

    private static func scanTool(_ tool: ChatToolActivity, visit: (ChatFindMatch.Field, String) -> Bool) -> Bool {
        if !visit(.toolTitle, tool.title) { return false }
        if let subtitle = tool.subtitle, !visit(.toolTitle, subtitle) { return false }
        if let note = tool.note, !visit(.toolTitle, note) { return false }
        if let preview = tool.preview?.text, !visit(.toolOutput, preview) { return false }
        if let changes = tool.fileChanges?.copyText, !visit(.toolOutput, changes) { return false }
        return scanQuestions(tool.questions, visit: visit)
    }

    private static func scanQuestions(_ questions: [ChatQuestion], visit: (ChatFindMatch.Field, String) -> Bool) -> Bool {
        for question in questions {
            if let header = question.header, !visit(.question, header) { return false }
            if !visit(.question, question.text) { return false }
            for option in question.options {
                if !visit(.question, option.label) { return false }
                if let detail = option.detail, !visit(.question, detail) { return false }
            }
            if let answer = question.answer, !visit(.question, answer) { return false }
        }
        return true
    }
}
