import GhosttyTerminal
import Observation
import SwiftUI
import UIKit

/// Remote terminal output is untrusted. Ordinary web links cross from Ghostty
/// into the system URL opener; local media paths open only inside the in-app
/// Host previewer after strict extension validation, never the system opener.
enum TerminalLinkPolicy {
    private static let trailingTrimmedCharacters = CharacterSet(charactersIn: ".,;:!?")
    private static let leadingMediaWrapperCharacters = CharacterSet(charactersIn: "\"'`<([{")
    private static let trailingMediaWrapperCharacters = CharacterSet(charactersIn: "\"'`>")

    static func url(for link: String) -> URL? {
        guard let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty
        else {
            return nil
        }
        return url
    }

    static func mediaPath(for raw: String) -> String? {
        let candidate = trimmedMediaCandidate(raw)
        guard !candidate.isEmpty else { return nil }
        let resolved: String
        if candidate.lowercased().hasPrefix("file:") {
            guard let path = ChatImagePath.resolve(candidate, cwd: nil) else { return nil }
            resolved = path
        } else if candidate.hasPrefix("/") || candidate.hasPrefix("~/") {
            guard !candidate.hasPrefix("//") else { return nil }
            resolved = candidate
        } else {
            return nil
        }
        guard !resolved.hasPrefix("//"),
              ChatImageLink.path(written: resolved) != nil
        else {
            return nil
        }
        return resolved
    }

    static func url(
        inViewportLines lines: [String],
        atRow row: Int,
        column: Int,
        gridColumns: Int
    ) -> URL? {
        guard let joined = joinedLogicalLine(
            inViewportLines: lines,
            atRow: row,
            column: column,
            gridColumns: gridColumns)
        else {
            return nil
        }
        return webURL(in: joined.text, atCharacterOffset: joined.offset)
    }

    static func mediaPath(
        inViewportLines lines: [String],
        atRow row: Int,
        column: Int,
        gridColumns: Int
    ) -> String? {
        guard let joined = joinedLogicalLine(
            inViewportLines: lines,
            atRow: row,
            column: column,
            gridColumns: gridColumns)
        else {
            return nil
        }
        return mediaPath(in: joined.text, atCharacterOffset: joined.offset)
    }

    static func webURLTargets(inViewportText text: String, gridColumns: Int? = nil) -> [String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0.last == "\r" ? $0.dropLast() : $0[...])
        }
        guard !lines.isEmpty else { return [] }
        let effectiveColumns = gridColumns ?? max(1, lines.map(\.count).max() ?? 1)
        var results: [String] = []
        var seen: Set<String> = []
        var row = 0
        while row < lines.count {
            let group = logicalLineGroup(
                inViewportLines: lines,
                startingAt: row,
                gridColumns: effectiveColumns)
            row = group.endRow + 1
            // Single-row URLs are already found by AttachLinkScanner; only emit
            // joined multi-row URLs here so single-line scanning stays untouched.
            guard group.endRow > group.startRow else { continue }
            for target in allWebURLTargets(in: group.combined) where seen.insert(target).inserted {
                results.append(target)
            }
        }
        return results
    }

    private struct LogicalLineGroup {
        let startRow: Int
        let endRow: Int
        let combined: String
        let rowStartOffsets: [Int]
        let rowStripCounts: [Int]
        let rowContentCounts: [Int]
    }

    private static func logicalLineGroup(
        inViewportLines lines: [String],
        startingAt startRow: Int,
        gridColumns: Int
    ) -> LogicalLineGroup {
        var endRow = startRow
        var stripCounts = [0]
        while endRow + 1 < lines.count,
              let strip = wrapJoinLowerPrefixCount(
                  upper: lines[endRow],
                  lower: lines[endRow + 1],
                  gridColumns: gridColumns)
        {
            stripCounts.append(strip)
            endRow += 1
        }
        return buildLogicalLineGroup(
            inViewportLines: lines,
            startRow: startRow,
            endRow: endRow,
            stripCounts: stripCounts)
    }

    private static func buildLogicalLineGroup(
        inViewportLines lines: [String],
        startRow: Int,
        endRow: Int,
        stripCounts: [Int]
    ) -> LogicalLineGroup {
        var combined = ""
        var rowStartOffsets: [Int] = []
        var rowContentCounts: [Int] = []
        rowStartOffsets.reserveCapacity(endRow - startRow + 1)
        rowContentCounts.reserveCapacity(endRow - startRow + 1)

        for (offset, index) in (startRow ... endRow).enumerated() {
            let strip = stripCounts[offset]
            let trimmed = trimTrailingHorizontalWhitespace(lines[index])
            let slice: Substring
            if strip > 0 {
                let start = trimmed.index(
                    trimmed.startIndex,
                    offsetBy: min(strip, trimmed.count))
                slice = trimmed[start...]
            } else {
                slice = trimmed[...]
            }
            rowStartOffsets.append(combined.count)
            rowContentCounts.append(slice.count)
            combined += slice
        }

        return LogicalLineGroup(
            startRow: startRow,
            endRow: endRow,
            combined: combined,
            rowStartOffsets: rowStartOffsets,
            rowStripCounts: stripCounts,
            rowContentCounts: rowContentCounts)
    }

    private static func joinedLogicalLine(
        inViewportLines lines: [String],
        atRow row: Int,
        column: Int,
        gridColumns: Int
    ) -> (text: String, offset: Int)? {
        guard row >= 0, row < lines.count, column >= 0 else { return nil }
        guard column < lines[row].count else { return nil }

        var groupStart = row
        var backwardStrips: [Int] = []
        while groupStart > 0,
              let strip = wrapJoinLowerPrefixCount(
                  upper: lines[groupStart - 1],
                  lower: lines[groupStart],
                  gridColumns: gridColumns)
        {
            backwardStrips.append(strip)
            groupStart -= 1
        }

        var stripCounts = [0] + backwardStrips.reversed()
        var groupEnd = row
        while groupEnd + 1 < lines.count,
              let strip = wrapJoinLowerPrefixCount(
                  upper: lines[groupEnd],
                  lower: lines[groupEnd + 1],
                  gridColumns: gridColumns)
        {
            stripCounts.append(strip)
            groupEnd += 1
        }

        let group = buildLogicalLineGroup(
            inViewportLines: lines,
            startRow: groupStart,
            endRow: groupEnd,
            stripCounts: stripCounts)
        let rowIndexInGroup = row - groupStart
        let strip = group.rowStripCounts[rowIndexInGroup]
        let contentCount = group.rowContentCounts[rowIndexInGroup]
        guard column >= strip, column < strip + contentCount else { return nil }
        let targetOffset = group.rowStartOffsets[rowIndexInGroup] + (column - strip)
        return (group.combined, targetOffset)
    }

    private static func trimmedMediaCandidate(_ raw: String) -> String {
        let whitespaceTrimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !whitespaceTrimmed.isEmpty else { return "" }

        var start = whitespaceTrimmed.startIndex
        while start < whitespaceTrimmed.endIndex,
              whitespaceTrimmed[start].unicodeScalars.allSatisfy({ leadingMediaWrapperCharacters.contains($0) })
        {
            start = whitespaceTrimmed.index(after: start)
        }
        guard start < whitespaceTrimmed.endIndex else { return "" }

        var end = whitespaceTrimmed.endIndex
        while end > start {
            let trimmedEnd = trimmedCandidateEnd(in: whitespaceTrimmed, start: start, end: end)
            end = trimmedEnd
            guard end > start else { break }
            let lastIndex = whitespaceTrimmed.index(before: end)
            if whitespaceTrimmed[lastIndex].unicodeScalars.allSatisfy({ trailingMediaWrapperCharacters.contains($0) }) {
                end = lastIndex
                continue
            }
            break
        }
        guard start < end else { return "" }
        return String(whitespaceTrimmed[start ..< end])
    }

    private static func mediaPath(in text: String, atCharacterOffset targetOffset: Int) -> String? {
        guard targetOffset >= 0, targetOffset < text.count else { return nil }
        let targetIndex = text.index(text.startIndex, offsetBy: targetOffset)

        var searchStart = text.startIndex
        while searchStart < text.endIndex {
            guard let match = text.range(
                of: "file://",
                options: [.caseInsensitive],
                range: searchStart ..< text.endIndex)
            else { break }
            searchStart = match.upperBound

            guard hasValidSchemeBoundary(in: text, before: match.lowerBound) else {
                continue
            }

            var rawEnd = match.upperBound
            while rawEnd < text.endIndex, !isCandidateTerminator(text[rawEnd]) {
                rawEnd = text.index(after: rawEnd)
            }

            let trimmedEnd = trimmedCandidateEnd(in: text, start: match.lowerBound, end: rawEnd)
            guard trimmedEnd > match.upperBound else { continue }

            if targetIndex >= match.lowerBound && targetIndex < trimmedEnd,
               let parsed = mediaPath(for: String(text[match.lowerBound ..< trimmedEnd]))
            {
                return parsed
            }
        }

        for range in ChatImageLink.pathRanges(in: text) {
            if targetIndex >= range.lowerBound && targetIndex < range.upperBound,
               let parsed = mediaPath(for: String(text[range]))
            {
                return parsed
            }
        }

        return nil
    }

    /// Returns the number of leading margin characters to strip from `lower` when
    /// `upper` and `lower` represent one soft-wrapped logical line, or `nil` if
    /// they are separate lines.
    private static func wrapJoinLowerPrefixCount(
        upper: String,
        lower: String,
        gridColumns: Int
    ) -> Int? {
        guard gridColumns > 0, !upper.isEmpty, !lower.isEmpty else { return nil }

        // 1. Standard full-width terminal soft wrap with no left margin.
        if upper.count >= gridColumns,
           let upperLast = upper.last,
           let lowerFirst = lower.first,
           !upperLast.isWhitespace,
           !lowerFirst.isWhitespace
        {
            return 0
        }

        let upperTrimmed = trimTrailingHorizontalWhitespace(upper)
        guard let upperLast = upperTrimmed.last, !upperLast.isWhitespace else { return nil }

        let upperMargin = leadingMarginPrefix(of: upperTrimmed)
        let lowerMargin = leadingMarginPrefix(of: lower)
        let lowerContent = lower.dropFirst(lowerMargin.count)
        guard let lowerFirst = lowerContent.first, !lowerFirst.isWhitespace else { return nil }

        // Never glue two separate URLs or filesystem paths stacked on adjacent rows,
        // unless the upper row explicitly ended with an assignment/delimiter inside a URL.
        if startsIndependentURLOrPath(lowerContent),
           !(upperLast == "=" || upperLast == "," || upperLast == ";")
        {
            return nil
        }

        // Never glue a new list bullet item (e.g. "• mlx-router #39...") or a
        // parenthetical prose clause (e.g. "(feat/solver-core → main)") onto the end of a URL line.
        if startsNewBulletItem(lowerContent) || lowerFirst == "(" || lowerFirst == "[" || lowerFirst == "{" {
            return nil
        }

        // 2. Padded, indented, quoted, or box-bordered TUI wrap (e.g. OMP, Claude Code).
        if !lowerMargin.isEmpty,
           marginsMatchForWrap(upper: upperTrimmed, upperMargin: upperMargin, lowerMargin: lowerMargin)
        {
            let upperContent = upperTrimmed.dropFirst(min(upperTrimmed.count, lowerMargin.count))
            guard !upperContent.isEmpty else { return nil }
            let rightAllowance = max(6, lowerMargin.count * 2 + 2)
            let reachesRightEdge = upper.count >= gridColumns
                || upperTrimmed.count >= max(24, gridColumns - rightAllowance)
            let isLongUnbrokenRow = !upperContent.contains(where: \.isWhitespace)
                && upperContent.count >= 60
            let endsWithLongURLPrefix = trailingToken(in: upperContent).map { token in
                let lowercased = token.lowercased()
                return (lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://"))
                    && token.count >= 40
            } ?? false

            if reachesRightEdge || isLongUnbrokenRow || endsWithLongURLPrefix {
                return lowerMargin.count
            }
            return nil
        }

        // 3. Zero-indent right-margined pure-token wrap (e.g. a bare URL padded only on the right).
        if lowerMargin.isEmpty,
           upperMargin.isEmpty,
           !upperTrimmed.contains(where: \.isWhitespace)
        {
            let reachesRightEdge = upper.count >= gridColumns
                || upperTrimmed.count >= max(40, gridColumns - 6)
            if reachesRightEdge || upperTrimmed.count >= 60 {
                return 0
            }
        }

        return nil
    }

    private static func trimTrailingHorizontalWhitespace(_ line: String) -> String {
        var end = line.endIndex
        while end > line.startIndex {
            let previous = line.index(before: end)
            let ch = line[previous]
            if ch == " " || ch == "\t" {
                end = previous
            } else {
                break
            }
        }
        return String(line[..<end])
    }

    /// Extracts a consistent TUI left gutter: either `1...8` spaces or optional
    /// spaces + a single box/quote glyph (`│`, `┃`, `║`, `▏`, `▎`, `▍`, `▌`, `|`, `>`)
    /// + optional spaces.
    private static func leadingMarginPrefix(of line: String) -> String {
        var index = line.startIndex
        var leadingSpaces = 0
        while index < line.endIndex, line[index] == " ", leadingSpaces < 8 {
            index = line.index(after: index)
            leadingSpaces += 1
        }
        if index < line.endIndex, leadingSpaces <= 4, isVerticalGutterCharacter(line[index]) {
            index = line.index(after: index)
            var trailingSpaces = 0
            while index < line.endIndex, line[index] == " ", trailingSpaces < 4 {
                index = line.index(after: index)
                trailingSpaces += 1
            }
            return String(line[..<index])
        }
        return leadingSpaces > 0 ? String(line[..<index]) : ""
    }

    private static func isVerticalGutterCharacter(_ ch: Character) -> Bool {
        switch ch {
        case "│", "┃", "║", "▏", "▎", "▍", "▌", "|", ">":
            return true
        default:
            return false
        }
    }

    private static func marginsMatchForWrap(
        upper: String,
        upperMargin: String,
        lowerMargin: String
    ) -> Bool {
        if upperMargin == lowerMargin {
            return true
        }
        // Handle bulleted lines like `"  - https://..."` wrapping onto `"    continuation"`.
        guard lowerMargin.allSatisfy({ $0 == " " }),
              upper.count > lowerMargin.count
        else {
            return false
        }
        let upperPrefix = upper.prefix(lowerMargin.count)
        guard upperPrefix.last == " " else { return false }
        let trimmedPrefix = upperPrefix.trimmingCharacters(in: .whitespaces)
        return trimmedPrefix == "-" || trimmedPrefix == "*" || trimmedPrefix == "•"
    }

    private static func trailingToken(in text: Substring) -> Substring? {
        guard !text.isEmpty else { return nil }
        if let lastSpace = text.lastIndex(where: \.isWhitespace) {
            let afterSpace = text.index(after: lastSpace)
            return afterSpace < text.endIndex ? text[afterSpace...] : nil
        }
        return text
    }

    private static func startsIndependentURLOrPath(_ text: Substring) -> Bool {
        let lowercased = text.prefix(8).lowercased()
        if lowercased.hasPrefix("http://")
            || lowercased.hasPrefix("https://")
            || lowercased.hasPrefix("file://")
        {
            return true
        }
        return text.hasPrefix("/") || text.hasPrefix("~/")
    }

    private static func startsNewBulletItem(_ text: Substring) -> Bool {
        guard let first = text.first else { return false }
        let after = text.index(after: text.startIndex)
        guard after < text.endIndex, text[after].isWhitespace else { return false }
        return bulletMarkerCharacters.contains(first)
    }

    private static let bulletMarkerCharacters: Set<Character> = [
        "•", "◦", "▪", "●", "○", "▸", "▹", "⁃", "–", "—", "-", "*", "+",
    ]

    private static func allWebURLTargets(in text: String) -> [String] {
        var targets: [String] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex {
            let httpRange = text.range(
                of: "http://",
                options: [.caseInsensitive],
                range: searchStart ..< text.endIndex)
            let httpsRange = text.range(
                of: "https://",
                options: [.caseInsensitive],
                range: searchStart ..< text.endIndex)
            let match: Range<String.Index>? = switch (httpRange, httpsRange) {
            case let (lhs?, rhs?):
                lhs.lowerBound <= rhs.lowerBound ? lhs : rhs
            case let (lhs?, nil):
                lhs
            case let (nil, rhs?):
                rhs
            case (nil, nil):
                nil
            }
            guard let match else { break }
            searchStart = match.upperBound
            guard hasValidSchemeBoundary(in: text, before: match.lowerBound) else { continue }
            var rawEnd = match.upperBound
            while rawEnd < text.endIndex, !isCandidateTerminator(text[rawEnd]) {
                rawEnd = text.index(after: rawEnd)
            }
            let trimmedEnd = trimmedCandidateEnd(in: text, start: match.lowerBound, end: rawEnd)
            guard trimmedEnd > match.upperBound else { continue }
            let candidate = String(text[match.lowerBound ..< trimmedEnd])
            if url(for: candidate) != nil {
                targets.append(candidate)
            }
        }
        return targets
    }

    private static func webURL(in text: String, atCharacterOffset targetOffset: Int) -> URL? {
        guard targetOffset >= 0, targetOffset < text.count else { return nil }
        let targetIndex = text.index(text.startIndex, offsetBy: targetOffset)
        var searchStart = text.startIndex

        while searchStart < text.endIndex {
            let httpRange = text.range(
                of: "http://",
                options: [.caseInsensitive],
                range: searchStart ..< text.endIndex)
            let httpsRange = text.range(
                of: "https://",
                options: [.caseInsensitive],
                range: searchStart ..< text.endIndex)

            let match: Range<String.Index>? = switch (httpRange, httpsRange) {
            case let (lhs?, rhs?):
                lhs.lowerBound <= rhs.lowerBound ? lhs : rhs
            case let (lhs?, nil):
                lhs
            case let (nil, rhs?):
                rhs
            case (nil, nil):
                nil
            }

            guard let match else { break }
            searchStart = match.upperBound

            guard hasValidSchemeBoundary(in: text, before: match.lowerBound) else {
                continue
            }

            var rawEnd = match.upperBound
            while rawEnd < text.endIndex, !isCandidateTerminator(text[rawEnd]) {
                rawEnd = text.index(after: rawEnd)
            }

            let trimmedEnd = trimmedCandidateEnd(in: text, start: match.lowerBound, end: rawEnd)
            guard trimmedEnd > match.upperBound else { continue }

            if targetIndex >= match.lowerBound && targetIndex < trimmedEnd,
               let parsed = url(for: String(text[match.lowerBound ..< trimmedEnd]))
            {
                return parsed
            }
        }

        return nil
    }

    private static func hasValidSchemeBoundary(in text: String, before index: String.Index) -> Bool {
        guard index > text.startIndex else { return true }
        let previousIndex = text.index(before: index)
        let previous = text[previousIndex]
        if previous == "/" || previous.isASCII && (previous.isLetter || previous.isNumber) {
            return false
        }
        if previous == ":" {
            var cursor = previousIndex
            var schemeLength = 0
            while cursor > text.startIndex {
                let candidateIndex = text.index(before: cursor)
                let ch = text[candidateIndex]
                if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".") {
                    cursor = candidateIndex
                    schemeLength += 1
                } else {
                    break
                }
            }
            if schemeLength > 0 {
                return false
            }
        }
        return true
    }

    private static func isCandidateTerminator(_ ch: Character) -> Bool {
        if ch.isWhitespace { return true }
        switch ch {
        case "\"", "'", "<", ">", "`", "•", "◦", "▪", "●", "○":
            return true
        default:
            return ch.unicodeScalars.contains {
                $0.value < 0x20 || $0.value == 0x7F || (0x2500...0x257F).contains($0.value)
            }
        }
    }

    private static func trimmedCandidateEnd(
        in text: String,
        start: String.Index,
        end: String.Index
    ) -> String.Index {
        var currentEnd = end
        while currentEnd > start {
            let lastIndex = text.index(before: currentEnd)
            let last = text[lastIndex]
            if last.unicodeScalars.allSatisfy({ trailingTrimmedCharacters.contains($0) }) {
                currentEnd = lastIndex
                continue
            }
            if let opener = matchingOpener(for: last) {
                let slice = text[start ..< currentEnd]
                let openCount = slice.count { $0 == opener }
                let closeCount = slice.count { $0 == last }
                if closeCount > openCount {
                    currentEnd = lastIndex
                    continue
                }
            }
            break
        }
        return currentEnd
    }

    private static func matchingOpener(for closer: Character) -> Character? {
        switch closer {
        case ")": return "("
        case "]": return "["
        case "}": return "{"
        default: return nil
        }
    }
}

struct TerminalLinkConfirmation: Identifiable, Equatable {
    let id = UUID()
    let url: URL
}

@MainActor
@Observable
final class TerminalLinkPromptState {
    var pending: TerminalLinkConfirmation?

    func request(_ url: URL) {
        pending = TerminalLinkConfirmation(url: url)
    }

    func confirm(using open: (URL) -> Void) {
        guard let url = pending?.url else { return }
        pending = nil
        open(url)
    }

    func cancel() {
        pending = nil
    }
}

/// The standard keyboard asks the terminal for clipboard state synchronously.
/// Keep that system IPC behind a seam so unit tests never depend on the
/// Simulator pasteboard service being responsive.
@MainActor
struct TerminalClipboard {
    let string: () -> String?
    let hasStrings: () -> Bool
    let hasImages: () -> Bool
    let types: () -> [String]
    let attachment: () -> ClipboardAttachment
    let attachments: () -> [ClipboardAttachment]

    init(
        string: @escaping () -> String?,
        hasStrings: @escaping () -> Bool,
        hasImages: @escaping () -> Bool = { false },
        types: @escaping () -> [String] = { [] },
        attachment: @escaping () -> ClipboardAttachment = { .image(ClipboardImageSelection(content: .noImage)) },
        attachments: (() -> [ClipboardAttachment])? = nil
    ) {
        self.string = string
        self.hasStrings = hasStrings
        self.hasImages = hasImages
        self.types = types
        self.attachment = attachment
        self.attachments = attachments ?? { [attachment()] }
    }

    static let system = TerminalClipboard(
        string: { UIPasteboard.general.string },
        hasStrings: { UIPasteboard.general.hasStrings },
        hasImages: { UIPasteboard.general.hasImages },
        types: { ClipboardAttachment.allTypes(in: UIPasteboard.general) },
        attachment: { ClipboardAttachment.current() },
        attachments: { ClipboardAttachment.currentAll() })
}

/// A handle on the live terminal for chrome that sits outside it. The reference
/// is weak and set by the surface itself, so an Agent switch rebuilding the
/// terminal cannot leave the keyboard toggle or Composer quick keys driving a
/// dead one. First-responder state is observable so Direct Input chrome can
/// refresh without waiting on an unrelated SwiftUI invalidation.
@MainActor
@Observable
final class TerminalKeyboardControl {
    weak var terminal: HeelerTerminalView? {
        didSet {
            if oldValue !== terminal {
                pendingModifiers = []
                lockedModifiers = []
            }
            oldValue?.onFirstResponderChange = nil
            if oldValue?.keyboardControl === self {
                oldValue?.keyboardControl = nil
            }
            terminal?.onFirstResponderChange = { [weak self] in
                self?.syncFirstResponder()
            }
            terminal?.keyboardControl = self
            syncFirstResponder()
        }
    }

    /// Ghostty first-responder intent. Distinct from software-keyboard inset:
    /// a hardware keyboard can keep this true with a zero footprint.
    private(set) var isFirstResponder = false

    var isKeyboardUp: Bool { isFirstResponder }

    func toggleKeyboard() {
        guard let terminal else { return }
        if terminal.isFirstResponder {
            terminal.dismissKeyboard()
        } else {
            terminal.requestKeyboard()
        }
    }

    func requestKeyboard() {
        terminal?.requestKeyboard()
    }

    func dismissKeyboard() {
        _ = terminal?.dismissKeyboard()
    }

    /// One-shot sticky modifiers for the ⌃/⌥ caps on the terminal key
    /// surfaces (#270). Tapping a modifier arms it for the next key only —
    /// on-screen `sendQuickKey` or the next physical press / `insertText`.
    /// Firing any mapped key consumes and clears it; tapping the armed
    /// modifier again disarms it. The quick row also offers an explicit lock.
    private(set) var pendingModifiers = TerminalKeyModifiers()
    private(set) var lockedModifiers = TerminalKeyModifiers()

    func toggleModifierLock(_ modifier: TerminalKeyModifiers) {
        if lockedModifiers.contains(modifier) {
            setModifierArmed(modifier, armed: false)
        } else {
            lockedModifiers.insert(modifier)
            pendingModifiers.insert(modifier)
        }
    }

    func consumeModifiers() {
        pendingModifiers = lockedModifiers
    }

    func isModifierArmed(_ modifier: TerminalKeyModifiers) -> Bool {
        pendingModifiers.contains(modifier)
    }

    func setModifierArmed(_ modifier: TerminalKeyModifiers, armed: Bool) {
        if armed {
            pendingModifiers.insert(modifier)
        } else {
            lockedModifiers.subtract(modifier)
            pendingModifiers.subtract(modifier)
        }
    }

    func toggleModifier(_ modifier: TerminalKeyModifiers) {
        setModifierArmed(modifier, armed: !isModifierArmed(modifier))
    }

    @discardableResult
    func sendQuickKey(
        _ key: AgentQuickKey,
        combining physicalModifiers: TerminalKeyModifiers = []
    ) -> Bool {
        let modifiers = pendingModifiers.union(physicalModifiers)
        guard let terminal, terminal.sendQuickKey(key, modifiers: modifiers) else {
            return false
        }
        consumeModifiers()
        return true
    }

    /// Control-only interrupt (Ctrl-C). Pre-armed Alt/Shift are discarded so
    /// the advertised chord cannot become Ctrl+Alt+C.
    func sendInterrupt() {
        lockedModifiers = []
        pendingModifiers = []
        guard let terminal, terminal.sendQuickKey(.character("c"), modifiers: .control) else {
            return
        }
    }

    /// Open Terminal uses the same key encoding while retaining the Shell's
    /// local-input gate. A blocked key must not consume pending modifiers.
    func sendTerminalKey(_ key: AgentQuickKey) {
        guard let terminal, terminal.isLocalInputEnabled else { return }
        sendQuickKey(key)
    }

    /// Stops inertial remote scroll, matching `sendQuickKey`'s reliable-input
    /// side effect, for routes that do not go through Ghostty `sendInput`.
    func noteReliableInputBegan() {
        terminal?.noteReliableInputBegan()
    }

    func setKeyboardMode(_ mode: TerminalKeyboardMode) {
        terminal?.setKeyboardMode(mode)
    }

    func paste(_ text: String) {
        terminal?.requestPaste(text)
    }

    private func syncFirstResponder() {
        let next = terminal?.isFirstResponder ?? false
        guard isFirstResponder != next else { return }
        isFirstResponder = next
    }
}

/// The interactive Ghostty surface. PTY bytes flow into an in-memory Ghostty
/// session, while its write and resize callbacks flow back to Attach.
enum TerminalTextInputStyle: Equatable {
    case terminal
    case naturalLanguage
}

enum TerminalKeyboardHandoffOutcome: Equatable {
    case settled
    case timedOut
    case cancelled
}

/// Keeps the emulator, including offscreen output and scrollback, with a
/// retained connection. A new feed always gets a new surface.
///
/// At most ``defaultMaximumWarmOffscreenSurfaces`` recently viewed offscreen
/// surfaces remain warm so switching back is instant; older offscreen surfaces
/// and any offscreen surfaces present on memory warning release their
/// `HeelerTerminalView` Metal/scrollback backing while keeping the attach alive.
@MainActor
final class TerminalSurfaceRetention {
    static let defaultMaximumWarmOffscreenSurfaces = 1

    private struct WeakRetention {
        weak var value: TerminalSurfaceRetention?
    }

    private final class ReleaseObserver {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
    }

    private static var maximumWarmOffscreenSurfaces = defaultMaximumWarmOffscreenSurfaces
    private static var offscreenSequence: UInt64 = 0
    private static var warmOffscreenPool: [ObjectIdentifier: WeakRetention] = [:]
    private static var memoryWarningObserver: NSObjectProtocol?
    private static let releaseHandlers = NSMapTable<TerminalByteFeed, ReleaseObserver>.weakToStrongObjects()

    static var warmOffscreenSurfaceCount: Int {
        prunePool()
        return warmOffscreenPool.count
    }

    static func registerReleaseHandler(
        for feed: TerminalByteFeed,
        handler: @escaping @MainActor () -> Void
    ) {
        releaseHandlers.setObject(ReleaseObserver(handler), forKey: feed)
    }

    static func setMaximumWarmOffscreenSurfacesForTesting(_ limit: Int) {
        maximumWarmOffscreenSurfaces = max(0, limit)
        trimWarmOffscreenPool()
    }

    static func resetWarmOffscreenLimitForTesting() {
        maximumWarmOffscreenSurfaces = defaultMaximumWarmOffscreenSurfaces
    }

    static func releaseAllOffscreenSurfaces() {
        prunePool()
        let retentions = warmOffscreenPool.values.compactMap(\.value)
        for retention in retentions {
            retention.releaseOffscreenSurface()
        }
        warmOffscreenPool.removeAll()
    }

    private static func ensureMemoryWarningObserver() {
        guard memoryWarningObserver == nil else { return }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                TerminalSurfaceRetention.releaseAllOffscreenSurfaces()
            }
        }
    }

    private static func prunePool() {
        warmOffscreenPool = warmOffscreenPool.filter { _, ref in
            guard let retention = ref.value else { return false }
            return retention.isOffscreen && retention.surface != nil
        }
    }

    private static func trimWarmOffscreenPool() {
        prunePool()
        while warmOffscreenPool.count > maximumWarmOffscreenSurfaces {
            guard let oldest = warmOffscreenPool.values
                .compactMap(\.value)
                .min(by: { $0.lastDetachedAt < $1.lastDetachedAt })
            else { break }
            oldest.releaseOffscreenSurface()
        }
    }

    private var feed: TerminalByteFeed?
    private var surface: HeelerTerminalView?
    private var isOffscreen = false
    private var lastDetachedAt: UInt64 = 0
    private var releasedFeedID: ObjectIdentifier?
    private var viewportFallbackText: String?

    var hasSurface: Bool { surface != nil }

    func surface(for feed: TerminalByteFeed, make: () -> HeelerTerminalView) -> HeelerTerminalView {
        Self.ensureMemoryWarningObserver()
        markOnScreen()
        if self.feed === feed, let surface {
            surface.resumeOnscreenResources()
            return surface
        }
        clear()
        let surface = make()
        self.feed = feed
        self.surface = surface
        return surface
    }

    func takeViewportFallbackText(for feed: TerminalByteFeed) -> String? {
        guard releasedFeedID == ObjectIdentifier(feed) else {
            releasedFeedID = nil
            viewportFallbackText = nil
            return nil
        }
        let text = viewportFallbackText
        releasedFeedID = nil
        viewportFallbackText = nil
        return text
    }

    func clear(keepingKeyboard: Bool = false) {
        markOnScreen()
        detachCallbacksOnly(keepingKeyboard: keepingKeyboard)
        if let surface {
            feed?.detach(surface)
            surface.releaseOffscreenSurfaceBacking()
        }
        surface = nil
        feed = nil
        releasedFeedID = nil
        viewportFallbackText = nil
    }

    /// Callbacks come off synchronously so a retired surface can never write
    /// into a store it no longer belongs to; the keyboard is released a turn
    /// later, because this runs inside `makeUIView` when a surface is
    /// replaced (see `HeelerTerminalView.retireLocalInput`).
    ///
    /// `keepingKeyboard` leaves first responder with the surface for the
    /// screen that is taking the keyboard over; see
    /// `HeelerTerminalView.retireLocalInput(keepingKeyboard:)`.
    func detachCallbacks(keepingKeyboard: Bool = false) {
        Self.ensureMemoryWarningObserver()
        detachCallbacksOnly(keepingKeyboard: keepingKeyboard)
        guard let surface else { return }
        surface.pauseOffscreenResources()
        isOffscreen = true
        Self.offscreenSequence &+= 1
        lastDetachedAt = Self.offscreenSequence
        Self.warmOffscreenPool[ObjectIdentifier(self)] = WeakRetention(value: self)
        Self.trimWarmOffscreenPool()
    }

    private func detachCallbacksOnly(keepingKeyboard: Bool) {
        surface?.updateCallbacks(
            onSizeChanged: nil, onViewportTextChanged: nil,
            onSend: nil, onScroll: nil, onPaste: nil)
        surface?.inputController = nil
        surface?.setDialogSource(nil)
        surface?.onOpenLink = nil
        surface?.onOpenHostMedia = nil
        surface?.onFontSizeChanged = nil
        surface?.onKeyboardHandoffEnded = nil
        surface?.retireLocalInput(keepingKeyboard: keepingKeyboard)
    }

    private func markOnScreen() {
        isOffscreen = false
        Self.warmOffscreenPool.removeValue(forKey: ObjectIdentifier(self))
    }

    private func releaseOffscreenSurface() {
        guard isOffscreen, let surface else {
            markOnScreen()
            return
        }
        let releasedFeed = feed
        let fallback = surface.captureBoundedViewportFallbackText()
        markOnScreen()
        detachCallbacksOnly(keepingKeyboard: false)
        releasedFeed?.detach(surface)
        surface.releaseOffscreenSurfaceBacking()
        self.surface = nil
        self.feed = nil
        if let releasedFeed {
            releasedFeedID = ObjectIdentifier(releasedFeed)
            viewportFallbackText = fallback
            Self.releaseHandlers.object(forKey: releasedFeed)?.handler()
        }
    }
}

struct TerminalScreenView: View {
    let feed: TerminalByteFeed
    var retention: TerminalSurfaceRetention?
    #if DEBUG
    /// Reports creation and feed attachment of the concrete UIKit surface.
    /// It does not claim that Ghostty presented a frame.
    var onSurfaceAttached: (() -> Void)?
    #endif
    var onSizeChanged: ((_ cols: Int, _ rows: Int) -> Void)?
    var onViewportTextChanged: ((String) -> Void)?
    var onSend: ((Data) -> Void)?
    var onScroll: ((_ sequence: Data, _ rows: Int) -> Void)?
    var onScrollDragBegan: (() -> Void)?
    var onPaste: ((_ text: String, _ bracketed: Bool) -> Void)?
    /// Stages pasted clipboard media (images/videos) on the Host and pastes its path.
    var onPasteMedia: (@MainActor (ClipboardAttachment) -> Void)?
    /// Asked exactly once, as the surface is created: does this terminal
    /// inherit the keyboard from the one it replaced? Asking through a
    /// closure rather than a stored flag keeps the answer tied to the
    /// surface's creation instead of to how often SwiftUI evaluates the body.
    var claimsKeyboard: (@MainActor () -> Bool)?
    /// Reports whether an update-time responder handoff reached the current,
    /// visible terminal. The owner keeps Composer mounted on failure.
    var keyboardHandoffID: UUID?
    var isKeyboardHandoffCurrent: (@MainActor (_ id: UUID) -> Bool)?
    var onKeyboardHandoffResult: (@MainActor (_ id: UUID, _ succeeded: Bool) -> Void)?
    /// Reports whether this terminal settled the handoff or had to abandon it.
    var onKeyboardHandoffEnded: (@MainActor (
        _ id: UUID, _ outcome: TerminalKeyboardHandoffOutcome
    ) -> Void)?
    /// Handed the surface once it exists, so the Agent strip's toggle can
    /// raise and lower this terminal's keyboard.
    var keyboardControl: TerminalKeyboardControl?
    /// Handed the surface once it exists, so the message-jump chrome can
    /// drive remote scroll without holding the UIKit view itself.
    var inputController: TerminalInputController?
    var dialogSource: TerminalDialogSource?
    var clickConfirmation: TerminalClickConfirmation?
    var scrollControl: TerminalScrollControl?
    var isLocalInputEnabled = true
    /// Independent of keyboard mode: Composer still permits remote scrolling.
    var isRemoteScrollEnabled = true
    /// Applied before the first focus claim, including Agent tools handoffs.
    var initialKeyboardMode = TerminalKeyboardMode.text
    var textInputStyle = TerminalTextInputStyle.terminal
    var theme: TerminalTheme = .default
    /// The colors `theme` shows in this appearance, which a herdr-core attach
    /// reports as its display facts.
    var displayColors: TerminalThemeColors?
    var fontSize: Float = TerminalZoomSettings.defaultFontSize
    /// The columns the Host keeps, when fewer than fit the width: the cell
    /// grows until they fill it, so `fontSize` is the smallest the text goes.
    var hostColumnCap: Int?
    var fontFamily: String?
    /// Pinch-to-zoom and the ⌘+/⌘- shortcut change the size in place; the
    /// screen forwards the new value so it lands in the global setting.
    var onFontSizeChanged: ((Float) -> Void)?
    var onOpenHostMedia: ((String) -> Void)?
    var canDeliverSizeReport: (() -> Bool)?
    @Environment(\.openURL) private var openURL
    @State private var linkPrompt = TerminalLinkPromptState()

    init(feed: TerminalByteFeed) {
        self.feed = feed
    }

    var body: some View {
        TerminalScreenRepresentable(
            feed: feed,
            retention: retention,
            onSizeChanged: onSizeChanged,
            onViewportTextChanged: onViewportTextChanged,
            onSend: onSend,
            onScroll: onScroll,
            onScrollDragBegan: onScrollDragBegan,
            onPaste: onPaste,
            onPasteMedia: onPasteMedia,
            claimsKeyboard: claimsKeyboard,
            keyboardHandoffID: keyboardHandoffID,
            isKeyboardHandoffCurrent: isKeyboardHandoffCurrent,
            onKeyboardHandoffResult: onKeyboardHandoffResult,
            onKeyboardHandoffEnded: onKeyboardHandoffEnded,
            keyboardControl: keyboardControl,
            inputController: inputController,
            dialogSource: dialogSource,
            clickConfirmation: clickConfirmation,
            scrollControl: scrollControl,
            isLocalInputEnabled: isLocalInputEnabled,
            isRemoteScrollEnabled: isRemoteScrollEnabled,
            initialKeyboardMode: initialKeyboardMode,
            textInputStyle: textInputStyle,
            theme: theme,
            displayColors: displayColors,
            fontSize: fontSize,
            hostColumnCap: hostColumnCap,
            fontFamily: fontFamily,
            onFontSizeChanged: onFontSizeChanged,
            onOpenHostMedia: onOpenHostMedia,
            canDeliverSizeReport: canDeliverSizeReport,
            onPromptOpenLink: { url in linkPrompt.request(url) },
            debugSurfaceAttached: {
                #if DEBUG
                return onSurfaceAttached
                #else
                return nil
                #endif
            }())
            .alert(
                "Open link?",
                isPresented: Binding(
                    get: { linkPrompt.pending != nil },
                    set: { if !$0 { linkPrompt.cancel() } }
                ),
                presenting: linkPrompt.pending
            ) { _ in
                Button("Cancel", role: .cancel) {
                    linkPrompt.cancel()
                }
                Button("Open") {
                    linkPrompt.confirm { openURL($0) }
                }
            } message: { confirmation in
                Text(confirmation.url.absoluteString)
            }
    }

    @MainActor
    static func makeConfiguredTerminal(
        onSizeChanged: ((_ cols: Int, _ rows: Int) -> Void)? = nil,
        onViewportTextChanged: ((String) -> Void)? = nil,
        onSend: ((Data) -> Void)? = nil,
        onScroll: ((_ sequence: Data, _ rows: Int) -> Void)? = nil,
        onPaste: ((_ text: String, _ bracketed: Bool) -> Void)? = nil,
        theme: TerminalTheme = .default,
        fontSize: Float = TerminalZoomSettings.defaultFontSize,
        fontFamily: String? = nil,
        /// The center the terminal observes the keyboard through. Tests pass
        /// their own so one test's keyboard cannot end another test's
        /// handoff (#157); production keeps the default.
        notificationCenter: NotificationCenter = .default,
        clipboard: TerminalClipboard = .system
    ) -> HeelerTerminalView {
        let view = HeelerTerminalView(
            frame: .zero,
            onSizeChanged: onSizeChanged,
            onViewportTextChanged: onViewportTextChanged,
            onSend: onSend,
            onScroll: onScroll,
            onPaste: onPaste,
            theme: theme,
            fontSize: fontSize,
            fontFamily: fontFamily,
            clipboard: clipboard)
        view.installKeyboardSwitcher(notificationCenter: notificationCenter)
        return view
    }
}

private struct TerminalScreenRepresentable: UIViewRepresentable {
    let feed: TerminalByteFeed
    let retention: TerminalSurfaceRetention?
    let onSizeChanged: ((_ cols: Int, _ rows: Int) -> Void)?
    let onViewportTextChanged: ((String) -> Void)?
    let onSend: ((Data) -> Void)?
    let onScroll: ((_ sequence: Data, _ rows: Int) -> Void)?
    let onScrollDragBegan: (() -> Void)?
    let onPaste: ((_ text: String, _ bracketed: Bool) -> Void)?
    let onPasteMedia: (@MainActor (ClipboardAttachment) -> Void)?
    let claimsKeyboard: (@MainActor () -> Bool)?
    let keyboardHandoffID: UUID?
    let isKeyboardHandoffCurrent: (@MainActor (_ id: UUID) -> Bool)?
    let onKeyboardHandoffResult: (@MainActor (_ id: UUID, _ succeeded: Bool) -> Void)?
    let onKeyboardHandoffEnded: (@MainActor (
        _ id: UUID, _ outcome: TerminalKeyboardHandoffOutcome
    ) -> Void)?
    let keyboardControl: TerminalKeyboardControl?
    let inputController: TerminalInputController?
    let dialogSource: TerminalDialogSource?
    let clickConfirmation: TerminalClickConfirmation?
    let scrollControl: TerminalScrollControl?
    let isLocalInputEnabled: Bool
    let isRemoteScrollEnabled: Bool
    let initialKeyboardMode: TerminalKeyboardMode
    let textInputStyle: TerminalTextInputStyle
    let theme: TerminalTheme
    let displayColors: TerminalThemeColors?
    let fontSize: Float
    let hostColumnCap: Int?
    let fontFamily: String?
    let onFontSizeChanged: ((Float) -> Void)?
    let onOpenHostMedia: ((String) -> Void)?
    let canDeliverSizeReport: (() -> Bool)?
    let onPromptOpenLink: @MainActor (URL) -> Void
    let debugSurfaceAttached: (() -> Void)?

    func makeUIView(context: Context) -> HeelerTerminalView {
        let repaired = heelerRepairEnvironForGhostty()
        if repaired > 0 {
            AppLog.event(.warn, .app, "Repaired NULL environ slots before Ghostty init", fields: ["repaired": "\(repaired)"])
        }
        let onPromptOpenLink = onPromptOpenLink
        let onKeyboardHandoffEnded = onKeyboardHandoffEnded
        let make = { TerminalScreenView.makeConfiguredTerminal(
            onSizeChanged: onSizeChanged,
            onViewportTextChanged: onViewportTextChanged,
            onSend: onSend,
            onScroll: onScroll,
            onPaste: onPaste,
            theme: theme,
            fontSize: fontSize,
            fontFamily: fontFamily) }
        var isKept = retention != nil
        let view = retention?.surface(for: feed) {
            isKept = false
            return make()
        } ?? make()
        if !isKept, let fallback = retention?.takeViewportFallbackText(for: feed), !fallback.isEmpty {
            view.seedFallbackViewportText(fallback)
        }
        view.updateCallbacks(
            onSizeChanged: onSizeChanged, onViewportTextChanged: onViewportTextChanged,
            onSend: onSend, onScroll: onScroll, onPaste: onPaste,
            canDeliverSizeReport: canDeliverSizeReport)
        view.applyTheme(theme)
        view.applyFontSize(fontSize)
        view.applyHostColumnCap(hostColumnCap)
        view.applyFontFamily(fontFamily)
        view.onOpenLink = { url in onPromptOpenLink(url) }
        view.onOpenHostMedia = onOpenHostMedia
        view.onPasteMedia = onPasteMedia
        view.onScrollDragBegan = onScrollDragBegan
        // Only here, never in updateUIView: the intent belongs to this
        // terminal's first appearance, not to every state change after it.
        view.setKeyboardMode(initialKeyboardMode)
        view.raisesKeyboardWhenReady = claimsKeyboard?() ?? false
        keyboardControl?.terminal = view
        scrollControl?.terminal = view
        view.onKeyboardHandoffEnded = { [weak view, weak keyboardControl] id, outcome in
            guard let view else { return }
            if let keyboardControl, keyboardControl.terminal !== view { return }
            onKeyboardHandoffEnded?(id, outcome)
        }
        view.setTextInputStyle(textInputStyle)
        view.setLocalInputEnabled(isLocalInputEnabled)
        view.setRemoteScrollEnabled(isRemoteScrollEnabled)
        view.inputController = inputController
        view.setDialogSource(dialogSource)
        view.clickConfirmation = clickConfirmation
        reportDisplayColors()
        view.onCellPixelsChange = { [weak feed] width, height in
            feed?.updateDisplayFacts { $0.cell = .init(width: width, height: height) }
        }
        // The feed holds the surface weakly so a replaced UIKit view cannot be
        // kept alive by an obsolete terminal pipeline.
        feed.attach(view)
        // Always reconcile the Host's view of the grid on mount/remount so a
        // kept or replaced surface never stays stuck at a stale pre-leave size.
        view.reportCurrentGridIfNeeded()
        if isKept {
            view.reportViewportTextSoon()
        }
        debugSurfaceAttached?()
        return view
    }

    private func reportDisplayColors() {
        guard let displayColors else { return }
        feed.updateDisplayFacts {
            $0.foreground = displayColors.foreground
            $0.background = displayColors.background
            $0.cursor = displayColors.cursor
        }
    }

    func updateUIView(_ view: HeelerTerminalView, context: Context) {
        reportDisplayColors()
        let onPromptOpenLink = onPromptOpenLink
        let onKeyboardHandoffEnded = onKeyboardHandoffEnded
        view.updateCallbacks(
            onSizeChanged: onSizeChanged,
            onViewportTextChanged: onViewportTextChanged,
            onSend: onSend,
            onScroll: onScroll,
            onPaste: onPaste,
            canDeliverSizeReport: canDeliverSizeReport)
        view.onScrollDragBegan = onScrollDragBegan
        view.onPasteMedia = onPasteMedia
        // Ownership is established in makeUIView. An outgoing surface can
        // still update while its replacement is mounted; reclaiming these
        // observable controls here makes the two surfaces invalidate each
        // other indefinitely and routes input back to the retired surface.
        view.onKeyboardHandoffEnded = { [weak view, weak keyboardControl] id, outcome in
            guard let view else { return }
            if let keyboardControl, keyboardControl.terminal !== view { return }
            onKeyboardHandoffEnded?(id, outcome)
        }
        let claimsKeyboardOnEnable = !view.isLocalInputEnabled
            && isLocalInputEnabled
            && (claimsKeyboard?() ?? false)
        view.setTextInputStyle(textInputStyle)
        view.setLocalInputEnabled(isLocalInputEnabled)
        view.setRemoteScrollEnabled(isRemoteScrollEnabled)
        view.inputController = inputController
        view.resumeOnscreenResources()
        view.setDialogSource(dialogSource)
        view.clickConfirmation = clickConfirmation
        if claimsKeyboardOnEnable, let keyboardHandoffID {
            DispatchQueue.main.async { [weak view, weak keyboardControl] in
                guard let view,
                      view.window != nil,
                      view.isLocalInputEnabled,
                      keyboardControl?.terminal === view,
                      isKeyboardHandoffCurrent?(keyboardHandoffID) == true
                else {
                    onKeyboardHandoffResult?(keyboardHandoffID, false)
                    return
                }
                onKeyboardHandoffResult?(
                    keyboardHandoffID,
                    view.requestKeyboardHandoff(id: keyboardHandoffID))
            }
        }
        let repaired = heelerRepairEnvironForGhostty()
        if repaired > 0 {
            AppLog.event(.warn, .app, "Repaired NULL environ slots before Ghostty theme update", fields: ["repaired": "\(repaired)"])
        }
        view.applyTheme(theme)
        view.applyFontSize(fontSize)
        view.applyHostColumnCap(hostColumnCap)
        view.applyFontFamily(fontFamily)
        view.onFontSizeChanged = onFontSizeChanged
        view.reportCurrentGridIfNeeded()
        // Deliberately no viewport read here. A SwiftUI update must not write
        // back into the state it was driven by: reporting the viewport text
        // feeds the Attach Link index, whose observers include this very view,
        // and the update loops on itself until the app is wedged. Terminal
        // output already schedules a snapshot in `receive`, and a grid change
        // in the engine schedules one too (`onEngineResize`).
        view.onOpenLink = { url in onPromptOpenLink(url) }
        view.onOpenHostMedia = onOpenHostMedia
    }
}

/// When a terminal re-asserts its Ghostty layer scale after a size change.
///
/// libghostty rebuilds the surface's IOSurface asynchronously. Until its
/// renderer has, the layer's `contentsScale` is derived from the old surface's
/// pixel height over the new point height, and libghostty corrects that drift
/// only after a render it drives itself (`TerminalSurfaceCoordinator`'s
/// `onPostRender`). A terminal with nothing to draw, such as an idle Agent
/// behind a focused Composer with no cursor blink, renders no such frame, so a
/// keyboard raise can leave its content drawn at old-height / new-height of
/// its size in the top-left corner (2/3 on a 13-inch iPad in portrait). A
/// later layout pass sets the scale directly and requests that render.
struct TerminalSurfaceScaleSettle: Equatable, Sendable {
    /// When the follow-up passes run after a size change, in seconds from
    /// that change: once the renderer has had a few frames, after a standard
    /// rotation/split-view animation, again for slower iOS 26 spring transitions,
    /// and once more after cmux's viewport apply governor settles.
    static let followUpDelays: [TimeInterval] = [0.1, 0.35, 0.7, 1.1]
    private var lastBoundsSize: CGSize?

    /// Records one layout pass at `size`. True when the size changed since
    /// the previous pass, including the first one with a real size. The
    /// follow-up passes themselves keep the size, so they never reschedule.
    mutating func boundsDidLayout(size: CGSize) -> Bool {
        defer { lastBoundsSize = size }
        guard size.width > 0, size.height > 0 else { return false }
        return lastBoundsSize != size
    }
}

/// A grid as the Host is told about it: the columns and rows a resize report
/// carries, with the pixel metrics Ghostty measures them from left behind.
struct TerminalGridSize: Equatable, Sendable, CustomStringConvertible {
    let columns: Int
    let rows: Int

    var description: String { "\(columns)x\(rows)" }
}

/// What the keyboard-transition grid freeze is doing.
///
/// The freeze's edges are lifecycle facts — a keyboard claimed, a settled
/// frame published, the last in-flight callback consumed — but until this
/// existed the only trace of them was *when* resize reports happened to reach
/// the Host. Timing is exactly what cannot be read back: the thaw rides
/// Ghostty's asynchronous resize callbacks, so silence means "still frozen",
/// "nothing to report" and "the engine has not answered yet" all at once, and
/// a caller waiting on reports cannot tell which (#263).
enum TerminalGridReportPhase: Equatable, Sendable {
    /// Reports reach the Host as they arrive.
    case live
    /// Every report is held back; the keyboard is still moving.
    case deferring
    /// The thaw was asked for and is waiting on the callbacks that had
    /// already left Ghostty when it was.
    case flushing
}

/// Bridges Ghostty's sendable session callbacks onto the UI's main-actor
/// closures without making the transport layer depend on Ghostty types.
private final class TerminalResizeSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        latest &+= 1
        return latest
    }

    func current() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }
}

@MainActor
final class TerminalSessionCallbackBridge {
    var onSizeChanged: ((Int, Int) -> Void)?
    var canDeliverSizeReport: (() -> Bool)?
    var onViewportTextChanged: ((String) -> Void)?
    var onSend: ((Data) -> Void)?
    var onScroll: ((Data, Int) -> Void)?
    var onPaste: ((String, Bool) -> Void)?
    var onViewport: ((InMemoryTerminalViewport) -> Void)?
    /// Hears every grid the engine resizes to, whether or not the Host is
    /// told: what the viewport shows moves with it.
    var onEngineResize: (() -> Void)?
    var isSizeReportCurrent: ((_ columns: Int, _ rows: Int) -> Bool)?
    var onReliableInput: (() -> Void)?
    /// Reports every freeze transition. The return to `.live` carries the grid
    /// the thaw forwarded, or `nil` when the freeze had none to forward —
    /// the difference between "the settled grid reached the Host" and "the
    /// freeze ended having told it nothing", which nothing else records.
    var onGridReportPhaseChanged: ((
        _ phase: TerminalGridReportPhase, _ forwarded: TerminalGridSize?
    ) -> Void)?
    /// Fired after a deferred freeze returns to `.live`, so the view can reconcile
    /// any newer `terminalDidResize` grid that landed while `.flushing`.
    var onReturnedToLive: (() -> Void)?
    nonisolated private let resizeSequence = TerminalResizeSequence()
    private var pendingResizeReports: [UInt64: InMemoryTerminalViewport] = [:]
    private var lastProcessedResizeSequence: UInt64 = 0
    private var discardsResizeReportsThrough: UInt64 = 0
    private var defersSizeReports = false
    private var deferredSize: (columns: Int, rows: Int)?
    private var finishesSizeReportDeferralThrough: UInt64?
    private var suppressesDuplicateSize: (columns: Int, rows: Int)?
    private(set) var lastDeliveredGridSize: TerminalGridSize?
    private var lastNotifiedGridReportPhase = TerminalGridReportPhase.live

    /// Derived from the deferral bookkeeping rather than tracked alongside it,
    /// so the phase callers observe cannot drift from the one the reports obey.
    var gridReportPhase: TerminalGridReportPhase {
        guard defersSizeReports else { return .live }
        return finishesSizeReportDeferralThrough == nil ? .deferring : .flushing
    }

    init(
        onSizeChanged: ((Int, Int) -> Void)?,
        onViewportTextChanged: ((String) -> Void)?,
        onSend: ((Data) -> Void)?,
        onScroll: ((Data, Int) -> Void)?,
        onPaste: ((String, Bool) -> Void)?
    ) {
        self.onSizeChanged = onSizeChanged
        self.onViewportTextChanged = onViewportTextChanged
        self.onSend = onSend
        self.onScroll = onScroll
        self.onPaste = onPaste
    }

    nonisolated func send(_ data: Data) {
        Task { @MainActor [weak self] in
            self?.onReliableInput?()
            self?.onSend?(data)
        }
    }

    func scroll(_ sequence: Data, rows: Int) {
        onScroll?(sequence, rows)
    }

    nonisolated func resize(_ viewport: InMemoryTerminalViewport) {
        let sequence = resizeSequence.next()
        Task { @MainActor [weak self] in
            self?.receiveResize(viewport, sequence: sequence)
        }
    }

    func beginSizeReportDeferral() {
        // A Ghostty resize may already have left its callback thread while its
        // main-actor delivery is still queued. It describes the layout before
        // this freeze and must not become the deferred result merely because
        // its Task happens to run after the handoff begins.
        discardsResizeReportsThrough = max(
            discardsResizeReportsThrough, resizeSequence.current())
        defersSizeReports = true
        deferredSize = nil
        finishesSizeReportDeferralThrough = nil
        suppressesDuplicateSize = nil
        notifyGridReportPhase()
    }

    func finishSizeReportDeferral() {
        guard defersSizeReports else { return }
        // `resize` crosses onto the main actor asynchronously. Keep the freeze
        // in force until every callback that had already left Ghostty when the
        // thaw was requested has been consumed in sequence.
        finishesSizeReportDeferralThrough = resizeSequence.current()
        notifyGridReportPhase()
        completeSizeReportDeferralIfReady()
    }

    func provideAuthoritativeDeferredSize(columns: Int, rows: Int) {
        guard defersSizeReports else { return }
        deferredSize = (columns, rows)
    }

    /// Tells the Host a grid it may have missed: a cancelled freeze discards
    /// the grid it held, and Ghostty reports again only when the grid
    /// changes. Held like any other report while a freeze is in force; the
    /// engine's matching callback, if still in flight, is consumed once.
    func reportSettledSize(columns: Int, rows: Int) {
        guard !defersSizeReports else {
            deferredSize = (columns, rows)
            return
        }
        guard canDeliverSizeReport?() != false else {
            clearDeliveredGridSize()
            return
        }
        onSizeChanged?(columns, rows)
        if onSizeChanged != nil {
            lastDeliveredGridSize = TerminalGridSize(columns: columns, rows: rows)
        }
        suppressesDuplicateSize = (columns, rows)
    }

    func clearDeliveredGridSize() {
        lastDeliveredGridSize = nil
    }

    func cancelSizeReportDeferral() {
        discardsResizeReportsThrough = max(
            discardsResizeReportsThrough, resizeSequence.current())
        defersSizeReports = false
        deferredSize = nil
        finishesSizeReportDeferralThrough = nil
        suppressesDuplicateSize = nil
        notifyGridReportPhase()
    }

    private func receiveResize(
        _ viewport: InMemoryTerminalViewport,
        sequence: UInt64
    ) {
        onEngineResize?()
        pendingResizeReports[sequence] = viewport

        while let viewport = pendingResizeReports.removeValue(
            forKey: lastProcessedResizeSequence &+ 1)
        {
            lastProcessedResizeSequence &+= 1
            if lastProcessedResizeSequence > discardsResizeReportsThrough {
                let size = (columns: Int(viewport.columns), rows: Int(viewport.rows))
                if isSizeReportCurrent?(size.columns, size.rows) != false {
                    onViewport?(viewport)
                    if defersSizeReports {
                        deferredSize = size
                    } else {
                        deliverSize(size)
                    }
                }
            }
            completeSizeReportDeferralIfReady()
        }
    }

    private func completeSizeReportDeferralIfReady() {
        guard let finishSequence = finishesSizeReportDeferralThrough,
              lastProcessedResizeSequence >= finishSequence
        else { return }
        finishesSizeReportDeferralThrough = nil
        defersSizeReports = false
        // The Host hears the settled grid first, and the phase says `.live`
        // only once it has: an observer woken by the thaw must find the
        // report already delivered, not on its way.
        let forwarded = forwardDeferredSize()
        notifyGridReportPhase(forwarded: forwarded)
        onReturnedToLive?()
    }

    /// Hands the Host the one grid the freeze settled on and returns it, or
    /// returns `nil` when the freeze never learned a grid to forward — the
    /// next ordinary report speaks for it then.
    private func forwardDeferredSize() -> TerminalGridSize? {
        guard let deferredSize else { return nil }
        self.deferredSize = nil
        guard let onSizeChanged, canDeliverSizeReport?() != false else {
            // Do not leave a stale lastDeliveredGridSize blocking the next
            // settle pass once the view returns on stage.
            clearDeliveredGridSize()
            return nil
        }
        onSizeChanged(deferredSize.columns, deferredSize.rows)
        let delivered = TerminalGridSize(
            columns: deferredSize.columns, rows: deferredSize.rows)
        lastDeliveredGridSize = delivered
        // The surface delegate supplied the settled grid synchronously. The
        // equivalent engine callback can still be in Ghostty's IO pipeline;
        // consume that one duplicate when it arrives. A different current
        // grid clears the token and is delivered normally.
        suppressesDuplicateSize = deferredSize
        return delivered
    }

    private func notifyGridReportPhase(forwarded: TerminalGridSize? = nil) {
        let phase = gridReportPhase
        guard phase != lastNotifiedGridReportPhase else { return }
        lastNotifiedGridReportPhase = phase
        onGridReportPhaseChanged?(phase, forwarded)
    }

    private func deliverSize(_ size: (columns: Int, rows: Int)) {
        guard canDeliverSizeReport?() != false else {
            clearDeliveredGridSize()
            return
        }
        if let suppressedSize = suppressesDuplicateSize {
            suppressesDuplicateSize = nil
            if suppressedSize.columns == size.columns,
               suppressedSize.rows == size.rows
            {
                return
            }
        }
        onSizeChanged?(size.columns, size.rows)
        if onSizeChanged != nil {
            lastDeliveredGridSize = TerminalGridSize(columns: size.columns, rows: size.rows)
        }
    }

    func paste(_ text: String, bracketed: Bool) {
        onPaste?(text, bracketed)
    }

    func viewportTextDidChange(_ text: String) {
        onViewportTextChanged?(text)
    }
}

private final class TerminalInputTextPosition: UITextPosition {
    let index: Int
    let epoch: UInt64

    init(index: Int, epoch: UInt64) {
        self.epoch = epoch
        self.index = index
        super.init()
    }
}

private final class TerminalInputTextRange: UITextRange {
    private let startPosition: TerminalInputTextPosition
    private let endPosition: TerminalInputTextPosition

    override var start: UITextPosition { startPosition }
    override var end: UITextPosition { endPosition }
    override var isEmpty: Bool { startPosition.index == endPosition.index }
    var location: Int { startPosition.index }
    var length: Int { endPosition.index - startPosition.index }

    var epoch: UInt64 { startPosition.epoch }

    init(location: Int, length: Int, epoch: UInt64) {
        startPosition = TerminalInputTextPosition(index: location, epoch: epoch)
        endPosition = TerminalInputTextPosition(index: location + length, epoch: epoch)
        super.init()
    }
}

/// Where ``HeelerTerminalView`` sends one hardware key press.
enum HardwarePressRoute: Equatable {
    /// ⌘+ / ⌘−: the view steps the terminal zoom and swallows the press.
    case zoom(Float)
    /// Any other ⌘ chord: past Ghostty, up the responder chain to the scene's
    /// key commands.
    case sceneCommand
    /// Everything else: Ghostty, as before.
    case terminal
}

/// Identity of a physical key plus the modifiers that were actually held.
/// `pressesBegan` maps `UIPress` to this and calls
/// ``HeelerTerminalView/beginPhysicalKeyForArmedModifiers(_:token:)`` — the
/// only consume path for hardware presses.
struct ArmedModifierPhysicalKey: Equatable {
    var key: AgentQuickKey
    var physicalModifiers: TerminalKeyModifiers
}

private struct ArmedModifierEchoSuppression {
    let pressToken: ObjectIdentifier
    let expectedInsert: Character?
    let expectBackspace: Bool
}

/// A pan fed by trackpad and mouse-wheel scroll events alone. A scroll event
/// is not a touch, so it reaches a pan only through `allowedScrollTypesMask`;
/// refusing every other event keeps fingers on the touch-scroll pan.
private final class TerminalPointerScrollGestureRecognizer: UIPanGestureRecognizer {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedScrollTypesMask = .all
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func shouldReceive(_ event: UIEvent) -> Bool {
        event.type == .scroll
    }
}

/// The app-owned seam around libghostty-spm. It keeps keyboard policy and the
/// host-managed session lifecycle out of the SwiftUI screen.
final class HeelerTerminalView: UITerminalView, TerminalByteSink {
    private let callbackBridge: TerminalSessionCallbackBridge
    private static weak var sharedController: TerminalController?
    private static var sharedControllerTheme: TerminalTheme?
    private static var sharedControllerFont: (size: Float, family: String?)?

    private static func acquireController(
        theme: TerminalTheme, fontSize: Float, fontFamily: String?
    ) -> TerminalController {
        let config = terminalConfiguration(size: fontSize, family: fontFamily)
        if let existing = sharedController {
            if existing.setTheme(theme) {
                sharedControllerTheme = theme
            }
            if existing.setTerminalConfiguration(config) {
                sharedControllerFont = (fontSize, fontFamily)
            }
            return existing
        }
        let created = TerminalController(theme: theme, terminalConfiguration: config)
        sharedController = created
        sharedControllerTheme = theme
        sharedControllerFont = (fontSize, fontFamily)
        return created
    }

    private let terminalController: TerminalController
    private let clipboard: TerminalClipboard
    private var dialogInteraction: TerminalDialogInteraction?
    private var dialogScrollbar: TerminalScrollbar?
    private let confirmBand = UIView()
    var clickConfirmation: TerminalClickConfirmation? {
        didSet {
            guard oldValue !== clickConfirmation else { return }
            oldValue?.cancel()
            oldValue?.onChange = {}
            oldValue?.resolve = { _, _ in nil }
            oldValue?.typeChoice = { _, _, _ in false }
            oldValue?.stopTyping = {}
            clickConfirmation?.deliver = { [weak self] target in self?.sendConfirmedClick(target) }
            clickConfirmation?.resolve = { [weak self] choice, dialog in self?.currentTarget(of: choice, in: dialog) }
            clickConfirmation?.stopTyping = { [weak self] in self?.dialogInteraction?.stopAnswer() }
            clickConfirmation?.typeChoice = { [weak self] choice, dialog, finished in
                self?.dialogInteraction?.answer(choice, in: dialog, finished: finished) ?? false
            }
            clickConfirmation?.onChange = { [weak self] in self?.layoutConfirmBand() }
            layoutConfirmBand()
        }
    }
    weak var inputController: TerminalInputController? {
        didSet { synchronizeTextSession() }
    }
    private var documentEpoch: UInt64 = 0
    private var documentPane: ObjectIdentifier?
    private var paneInputEpoch: Int?

    private func synchronizeTextSession() {
        bindCmuxPaneForNativeScroll()
        let pane = inputController?.liveCmuxPane
        let current = pane.map(ObjectIdentifier.init)
        guard current != documentPane || pane?.inputEpoch != paneInputEpoch else { return }
        clickConfirmation?.cancel()
        documentPane = current
        paneInputEpoch = pane?.inputEpoch
        forgetTypedLine()
    }
    private weak var touchedPane: CmuxPaneAttach?
    private var touchedCell: CmuxPaneAttach.MouseTarget?
    private var touchedHistory = false

    private var atLiveEdge: Bool {
        if historyScrollView.isViewingHistory { return false }
        if historyScrollView.isDirectMode { return true }
        if dialogUsesAlternateScreen { return true }
        guard let bar = dialogScrollbar, bar.len == UInt64(gridPointMapper.rows), bar.total >= bar.len else { return false }
        return bar.offset == bar.total - bar.len
    }

    private func mouseCell(at point: CGPoint, in pane: CmuxPaneAttach) -> CmuxPaneAttach.MouseTarget? {
        let mapper = gridPointMapper
        let cells = CGRect(origin: mapper.gridOrigin, size: CGSize(width: CGFloat(mapper.columns) * mapper.cellSize.width,
                                                                   height: CGFloat(mapper.rows) * mapper.cellSize.height))
        guard window?.windowScene?.activationState == .foregroundActive, dialogMetricsReady,
              isRemoteScrollEnabled, pane.usesAlternateScreen == dialogUsesAlternateScreen,
              atLiveEdge, cells.contains(point), let cell = mapper.cell(at: point) else { return nil }
        if historyScrollView.isDirectMode {
            return pane.directMouseTarget(
                column: cell.column - 1, row: cell.row - 1,
                size: .init(columns: mapper.columns, rows: mapper.rows))
        }
        guard let text = terminalSession.readViewportText() else { return nil }
        return pane.mouseTarget(column: cell.column - 1, row: cell.row - 1,
                                size: .init(columns: mapper.columns, rows: mapper.rows),
                                viewport: text.components(separatedBy: "\n"))
    }
    private func currentTarget(of choice: TerminalDialogChoice, in dialog: DialogFingerprint?) -> CmuxPaneAttach.MouseTarget? {
        guard let pane = inputController?.liveCmuxPane,
              let point = dialogInteraction?.activationPoint(of: choice, in: dialog) else { return nil }
        return mouseCell(at: point, in: pane)
    }

    private func clickOrHold(_ target: CmuxPaneAttach.MouseTarget, at point: CGPoint) -> Bool {
        guard let confirmation = clickConfirmation else { sendConfirmedClick(target); return false }
        let reading = gridPointMapper.cell(at: point).flatMap {
            dialogInteraction?.reading(row: $0.row - 1, column: $0.column - 1)
        }
        return confirmation.tap(target, reading: reading, enabled: TerminalClickConfirmation.isEnabled())
    }

    private func sendConfirmedClick(_ target: CmuxPaneAttach.MouseTarget) {
        inputController?.liveCmuxPane?.click(target)
        forgetTypedLine()
    }

    private func layoutConfirmBand() {
        guard let held = clickConfirmation?.held, let region = dialogInteraction?.region(of: held.choice) else {
            confirmBand.isHidden = true
            return
        }
        if confirmBand.superview == nil {
            confirmBand.isUserInteractionEnabled = false
            confirmBand.isAccessibilityElement = false
            confirmBand.layer.cornerRadius = 3
            addSubview(confirmBand)
        }
        confirmBand.backgroundColor = UIColor.tintColor.withAlphaComponent(0.28)
        confirmBand.frame = region
        confirmBand.isHidden = false
        bringSubviewToFront(confirmBand)
    }

    func clickAccessibleOption(at point: CGPoint, grid: CmuxGrid) -> Bool {
        guard let pane = inputController?.liveCmuxPane, let cell = mouseCell(at: point, in: pane),
              cell.grid == grid else { return false }
        pane.click(cell)
        forgetTypedLine()
        return true
    }

    var dialogMetricsReady: Bool { hasTerminalGridMetrics && cellPixels != nil && gridReportPhase == .live }
    var dialogSelectionActive: Bool { hasInlineSelection }
    var dialogUsesAlternateScreen: Bool { modeTracker.isAlternateScreen }

    func setDialogSource(_ source: TerminalDialogSource?) {
        if let source {
            if dialogInteraction == nil { dialogInteraction = TerminalDialogInteraction(self) }
            let starting = dialogInteraction?.source?.session != source.session
            if starting { dialogInteraction?.detach() }
            dialogInteraction?.source = source
            if let dialogScrollbar { dialogInteraction?.scrollbarChanged(dialogScrollbar) }
            if starting { reportViewportTextSoon() }
        } else if let dialogInteraction {
            dialogInteraction.source = nil
            dialogInteraction.detach()
        }
    }

    let terminalSession: InMemoryTerminalSession
    private(set) var appliedTheme: TerminalTheme
    private(set) var appliedFontSize: Float
    private(set) var appliedFontFamily: String?
    /// The columns the Host keeps for this terminal, when fewer than fit the
    /// width. The size the surface draws at grows until they span it.
    private var hostColumnCap: Int?
    lazy var writeTerminalFont: (Float, String?) -> Bool = { [terminalController] size, family in
        terminalController.setTerminalConfiguration(HeelerTerminalView.terminalConfiguration(size: size, family: family))
    }
    private var fittedFontSize: Float?
    private var isApplyingFont = false
    private var widthBeforeFontChange: Int?
    private var fitQueued = false
    private var recentFits: [ContinuousClock.Instant] = []
    private var rateLimitRetry: Task<Void, Never>?
    private var isAwaitingFitMetrics = false
    private struct FitAttempt {
        var key: [Int] = []
        var steps = 0
        var lastCell: Int?
        var holdsBase = false
    }
    private var fitAttempt = FitAttempt()
    private static let fitStepLimit = 6
    private var fitRecheck: Task<Void, Never>?
    private static let fitRecheckDelay: Duration = .milliseconds(300)
    var onFontSizeChanged: ((Float) -> Void)?
    var onOpenLink: ((URL) -> Void)?
    var onOpenHostMedia: ((String) -> Void)?
    var onPasteMedia: (@MainActor (ClipboardAttachment) -> Void)?
    /// A finger starts or gives up a scroll.
    var onScrollDragBegan: (() -> Void)?
    /// The cell's size in device pixels changed.
    var onCellPixelsChange: ((_ width: Int, _ height: Int) -> Void)? {
        didSet { reportCellPixels() }
    }
    private var cellPixels: (width: Int, height: Int)?
    /// Raises the keyboard once this surface reaches a window. An Agent switch
    /// rebuilds the whole terminal, and the user who tapped a switcher chip
    /// was mid-conversation — dropping the keyboard would hide the switcher
    /// along with it.
    var raisesKeyboardWhenReady = false
    /// Notifies ``TerminalKeyboardControl`` when first-responder intent changes.
    var onFirstResponderChange: (() -> Void)?
    /// One-shot ⌃/⌥/⇧ from the app-owned key surfaces. Physical presses and
    /// `insertText` consult this so an armed modifier applies to the next
    /// hardware key; empty means Ghostty owns the event unchanged.
    weak var keyboardControl: TerminalKeyboardControl?
    /// Notifies ``TerminalScrollControl`` when DECSET alternate-screen state
    /// flips. `refs #268`.
    var onAlternateScreenChange: (() -> Void)?
    /// Notifies ``TerminalScrollControl`` that a touch (drag or momentum)
    /// scrolled by at least one row, and in which direction. Programmatic
    /// steps through ``scrollRows(towardOlderContent:rows:)`` do not fire it.
    var onTouchScroll: ((_ towardOlderContent: Bool) -> Void)?
    /// Completes the app-owned inset freeze for a responder handoff after the
    /// terminal's own keyboard frame has settled.
    var onKeyboardHandoffEnded: ((UUID, TerminalKeyboardHandoffOutcome) -> Void)?
    private var activeKeyboardHandoffID: UUID?
    /// How many times the input views have been rebuilt. Nothing else observes
    /// the rebuild that republishes the keyboard's settled frame after a
    /// handoff, and a lost rebuild costs the terminal a toolbar's worth of
    /// height without a crash to show for it.
    private(set) var inputViewRebuildCount = 0
    private var zoomBaseFontSize: Float?
    private var terminalInputView: UIView?
    /// The modes of the stream this surface shows: the feed's once one attaches
    /// it, and until then its own.
    private var modeSource = TerminalModeSource()
    private var modeTracker: TerminalModeTracker { modeSource.tracker }
    private var lastInputWindowSize: CGSize?
    private var defersLayoutForKeyboardTransition = false
    /// What ends the current freeze. A dismissal waits for `keyboardDidHide`;
    /// an inherited keyboard never leaves, so its settled signal is the frame
    /// change instead.
    private var keyboardTransitionEndsOnFrameChange = false
    /// An inherited keyboard first publishes the frame that still includes
    /// both responders' accessories. Rebuilding the input views publishes the
    /// destination-only frame; the handoff cannot settle before that second
    /// owned frame arrives.
    private var didReloadInputViewsForKeyboardHandoff = false
    /// The first owned keyboard frame can arrive synchronously from
    /// `becomeFirstResponder()`. Defer rebuilding until the responder-handoff
    /// owner has accepted the request, and coalesce any duplicate first
    /// frames that arrive in the meantime.
    private var keyboardHandoffReloadIsScheduled = false
    private var keyboardTransitionCycleID: UUID?
    private var keyboardTransitionFallbackTask: Task<Void, Never>?
    /// Test seam for process-wide keyboard notification ownership. Production
    /// reads the window-local layout guide directly.
    var keyboardLayoutFrameProvider: ((UIWindow) -> CGRect)?
    /// How long an unsettled handoff may keep the grid frozen before the
    /// freeze force-ends anyway — a leash for production, where the settle
    /// signal can fail to arrive. The Agent's keyboard inset guards an
    /// accepted handoff for longer than this, read when the terminal
    /// accepts; see `TerminalKeyboardInset.acceptResponderHandoff`.
    nonisolated static let keyboardTransitionFallbackDelay = Duration.milliseconds(500)
    /// Waits out ``keyboardTransitionFallbackDelay``. Tests pass a
    /// `ManualClock` sleeper so a loaded runner cannot end a handoff out
    /// from under them (#225), and a test that wants the leash passes it.
    var keyboardTransitionSleep: @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    private var keyboardGridReportTask: Task<Void, Never>?
    /// How long Ghostty gets to answer a settled layout before its grid is
    /// forwarded to the Host — long enough to coalesce one layout pass's
    /// several viewport reports into the final one.
    private static let gridSettleDelay: TimeInterval = 0.05
    /// How long the window must keep one size before its grid is forwarded.
    /// Longer than `gridSettleDelay`: a Stage Manager live resize pauses
    /// between drag samples, and every intermediate grid the Host hears is a
    /// full TUI redraw.
    private static let windowResizeSettleDelay: TimeInterval = 0.15
    /// How long a cmux terminal's height must hold before its grid is
    /// forwarded: longer than the gap between wrapped composer lines or a
    /// keyboard animation, and short enough that a settled change stays quick.
    private static let heightSettleDelay: TimeInterval = 0.35
    private var windowResizeTracker = TerminalWindowResizeTracker()
    private var lastLaidOutSize: CGSize?
    private var surfaceScaleSettle = TerminalSurfaceScaleSettle()
    private var surfaceScaleSettleTask: Task<Void, Never>?
    private var lastInterfaceOrientation: UIInterfaceOrientation?
    private var rotationRedrawTask: Task<Void, Never>?
    private nonisolated(unsafe) var orientationObserver: (any NSObjectProtocol)?
    /// A window or height resize froze grid reports and no thaw has forwarded
    /// its settled grid yet. A cancelled freeze must then report it itself.
    private var windowResizeGridIsPending = false
    private var responderGate = TerminalKeyboardResponderGate()
    /// The user's standing wish for the keyboard on this surface. Unlike
    /// `isFirstResponder` it survives UIKit's own resigns (a sheet,
    /// backgrounding) and the deferred release of a retired surface, so a
    /// replacement surface can read what the user last asked for.
    var wantsKeyboard: Bool { responderGate.userWantsKeyboard }
    private var viewportSnapshotTask: Task<Void, Never>?
    private var viewportSnapshotDeadline: ContinuousClock.Instant?
    private var hasPendingViewportSnapshot = false
    private(set) var isLocalInputEnabled = true
    private var isRemoteScrollEnabled = true
    private var textInputStyle = TerminalTextInputStyle.terminal
    private var defaultLeadingAssistantGroups: [UIBarButtonItemGroup]?
    private var defaultTrailingAssistantGroups: [UIBarButtonItemGroup]?
    private var textInputStorage = ""
    private var textInputSelection = NSRange(location: 0, length: 0)
    private var koreanResyllabification = HangulInput.ResyllabificationTransaction()
    private var terminalGridSize = (columns: 80, rows: 24)
    private var hasTerminalGridMetrics = false
    private var terminalCellSize = CGSize(width: 8, height: 16)
    private var touchScrollAccumulator = TerminalTouchScrollAccumulator()
    private nonisolated(unsafe) var touchScrollMomentumDisplayLink: CADisplayLink?
    private var touchScrollMomentum: TerminalTouchMomentum?
    private var touchScrollMomentumTimestamp: CFTimeInterval = 0
    private struct CmuxSizeBadgePair: Equatable {
        let serverColumns: Int
        let serverRows: Int
        let localColumns: Int
        let localRows: Int
    }

    let historyScrollView = TerminalHistoryScrollView()
    private let historyFindButton = UIButton(type: .system)
    private var historyFindBar: TerminalHistoryFindBar?
    private lazy var historyEditMenuDelegate = HistorySelectionEditMenuDelegate { [weak self] in
        self?.historyScrollView.copySelection()
    }
    private lazy var historyEditMenuInteraction = UIEditMenuInteraction(delegate: historyEditMenuDelegate)
    private let cmuxSizeBadge = UIButton(type: .system)
    private var cmuxSizeBadgeTask: Task<Void, Never>?
    private var lastCmuxServerSize: (columns: Int, rows: Int)?
    private var lastCmuxSizeBadgePair: CmuxSizeBadgePair?
    private weak var observedCmuxPane: CmuxPaneAttach?
    private var isPausedOffscreen = false
    /// Whether Ghostty draws: only on screen, and only where the direct cmux
    /// renderer does not paint over it.
    private(set) var isGhosttyVisible = true
    /// Where the pointer sat when its scroll began.
    private var pointerScrollLocation: CGPoint?
    /// Presses whose began event was rewritten through armed modifiers, so
    /// Ghostty must not also see their ended/cancelled counterparts.
    private var pressesConsumedByArmedModifiers: Set<ObjectIdentifier> = []
    /// ⌘ presses sent past Ghostty to the scene's key commands. Their
    /// releases follow the same path, so Ghostty never sees a release for a
    /// press it never received.
    private var pressesRoutedToSceneCommands: Set<ObjectIdentifier> = []
    /// Echo de-dup for the originating consumed press only. Cleared on that
    /// press's ended/cancelled, or on any non-matching insert/delete.
    private var echoSuppression: ArmedModifierEchoSuppression?

    private lazy var touchScrollGesture = UIPanGestureRecognizer(
        target: self,
        action: #selector(handleHerdrTouchScrollGesture(_:)))

    private lazy var pointerScrollGesture = TerminalPointerScrollGestureRecognizer(
        target: self,
        action: #selector(handleHerdrPointerScrollGesture(_:)))

    private lazy var zoomGesture = UIPinchGestureRecognizer(
        target: self,
        action: #selector(handleHerdrZoomGesture(_:)))

    private lazy var linkTapGesture: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleLinkTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        return tap
    }()

    private weak var inlineSelectionPan: UIPanGestureRecognizer?
    private weak var inlineSelectionTap: UITapGestureRecognizer?
    private var touchStoppedMomentum = false

    override var inputView: UIView? {
        terminalInputView
    }

    // Correction traits are pinned .no in every style: a terminal never
    // autocorrects (QuickType turns Space into accept-suggestion AND
    // send-key — double input to the PTY). The Composer's local draft does
    // autocorrect (see AgentComposerUITextView), so its candidate bar leaves
    // the keyboard at the Direct Input responder transfer; the keyboard inset
    // settles that height change. Only autocapitalization still varies with
    // the style.
    override var autocapitalizationType: UITextAutocapitalizationType {
        get { textInputStyle == .naturalLanguage ? .sentences : .none }
        set {}
    }

    override var beginningOfDocument: UITextPosition {
        guard super.markedTextRange == nil else {
            return super.beginningOfDocument
        }
        return TerminalInputTextPosition(index: 0, epoch: documentEpoch)
    }

    override var endOfDocument: UITextPosition {
        guard super.markedTextRange == nil else {
            return super.endOfDocument
        }
        return TerminalInputTextPosition(index: textInputStorage.utf16.count, epoch: documentEpoch)
    }

    override var selectedTextRange: UITextRange? {
        get {
            guard super.markedTextRange == nil else {
                return super.selectedTextRange
            }
            return TerminalInputTextRange(
                location: textInputSelection.location,
                length: textInputSelection.length, epoch: documentEpoch)
        }
        set {
            guard super.markedTextRange == nil,
                  let range = newValue as? TerminalInputTextRange
            else {
                super.selectedTextRange = newValue
                return
            }
            synchronizeTextSession()
            guard range.epoch == documentEpoch else { return }
            let length = textInputStorage.utf16.count
            let location = min(max(range.location, 0), length)
            let end = min(max(range.location + range.length, location), length)
            textInputSelection = NSRange(location: location, length: end - location)
        }
    }

    override func textRange(
        from fromPosition: UITextPosition,
        to toPosition: UITextPosition
    ) -> UITextRange? {
        guard super.markedTextRange == nil,
              let from = fromPosition as? TerminalInputTextPosition,
              let to = toPosition as? TerminalInputTextPosition
        else {
            return super.textRange(from: fromPosition, to: toPosition)
        }
        guard from.epoch == documentEpoch, to.epoch == documentEpoch else { return nil }
        return TerminalInputTextRange(
            location: min(from.index, to.index),
            length: abs(to.index - from.index), epoch: documentEpoch)
    }

    override func position(
        from position: UITextPosition,
        offset: Int
    ) -> UITextPosition? {
        guard super.markedTextRange == nil,
              let position = position as? TerminalInputTextPosition
        else {
            return super.position(from: position, offset: offset)
        }
        guard position.epoch == documentEpoch else { return nil }
        let index = position.index + offset
        guard index >= 0, index <= textInputStorage.utf16.count else { return nil }
        return TerminalInputTextPosition(index: index, epoch: documentEpoch)
    }

    override func position(
        from position: UITextPosition,
        in direction: UITextLayoutDirection,
        offset: Int
    ) -> UITextPosition? {
        guard position is TerminalInputTextPosition else {
            return super.position(from: position, in: direction, offset: offset)
        }
        return self.position(from: position, offset: offset)
    }

    override func compare(
        _ position: UITextPosition,
        to other: UITextPosition
    ) -> ComparisonResult {
        guard let lhs = position as? TerminalInputTextPosition,
              let rhs = other as? TerminalInputTextPosition
        else {
            return super.compare(position, to: other)
        }
        if lhs.index < rhs.index { return .orderedAscending }
        if lhs.index > rhs.index { return .orderedDescending }
        return .orderedSame
    }

    override func offset(
        from: UITextPosition,
        to toPosition: UITextPosition
    ) -> Int {
        guard let from = from as? TerminalInputTextPosition,
              let to = toPosition as? TerminalInputTextPosition
        else {
            return super.offset(from: from, to: toPosition)
        }
        return to.index - from.index
    }

    override func text(in range: UITextRange) -> String? {
        guard super.markedTextRange == nil,
              let range = range as? TerminalInputTextRange
        else {
            return super.text(in: range)
        }
        let text = textInputStorage as NSString
        guard range.epoch == documentEpoch, range.location >= 0, range.length >= 0,
              range.location + range.length <= text.length
        else { return nil }
        return text.substring(
            with: NSRange(location: range.location, length: range.length))
    }

    /// Nothing rides the keyboard any more: the input row lives in the app
    /// (see `ShellTerminalView`), where a keyboard-mode switch cannot tear it
    /// down, and where UIKit's candidate-row teardown cannot move it.
    override var inputAccessoryView: UIView? {
        nil
    }

    /// Only a tap on the input row raises the keyboard, so the surface refuses
    /// first responder until asked. The gate tracks the *user's* intent, and
    /// that intent survives a UIKit-initiated resign on purpose: backgrounding
    /// the app or presenting a sheet resigns the first responder, and UIKit
    /// restores it afterwards by asking again. Refusing there would leave the
    /// accessory bar on screen with no keyboard behind it and no way to type.
    /// `dismissKeyboard()` is what clears the intent.
    ///
    /// The gate also refuses mid-touch requests: Ghostty's `touchesBegan`
    /// calls `becomeFirstResponder()` on every body touch, which with the
    /// intent armed would raise the keyboard from taps the input-row policy
    /// never approved.
    override var canBecomeFirstResponder: Bool {
        isLocalInputEnabled && responderGate.mayBecomeFirstResponder
    }

    /// UIKit skips the `canBecomeFirstResponder` check when the view already
    /// *is* first responder — and a short backgrounding leaves exactly that
    /// state behind: the keyboard hides but the first responder survives.
    /// Ghostty's `touchesBegan` re-assert would then re-present the keyboard
    /// from any body tap, so the gate has to be applied here as well.
    @discardableResult
    override func becomeFirstResponder() -> Bool {
        if isFirstResponder, !responderGate.mayBecomeFirstResponder {
            return true
        }
        let accepted = super.becomeFirstResponder()
        onFirstResponderChange?()
        return accepted
    }

    /// Ghostty's `touchesEnded` dismisses the keyboard after any body tap or
    /// scroll. The accessory's dismiss button is this app's only intended
    /// dismissal, so a resign arriving mid-touch is Ghostty's and is refused;
    /// UIKit's resigns (sheets, backgrounding) arrive outside touch sequences
    /// and pass.
    @discardableResult
    override func resignFirstResponder() -> Bool {
        guard responderGate.mayResignFirstResponder else { return false }
        let resigned = super.resignFirstResponder()
        if resigned {
            onFirstResponderChange?()
        }
        return resigned
    }

    init(
        frame: CGRect,
        onSizeChanged: ((Int, Int) -> Void)?,
        onViewportTextChanged: ((String) -> Void)?,
        onSend: ((Data) -> Void)?,
        onScroll: ((Data, Int) -> Void)?,
        onPaste: ((String, Bool) -> Void)?,
        theme: TerminalTheme,
        fontSize: Float,
        fontFamily: String?,
        clipboard: TerminalClipboard
    ) {
        self.clipboard = clipboard
        let callbackBridge = TerminalSessionCallbackBridge(
            onSizeChanged: onSizeChanged,
            onViewportTextChanged: onViewportTextChanged,
            onSend: onSend,
            onScroll: onScroll,
            onPaste: onPaste)
        self.callbackBridge = callbackBridge
        terminalSession = InMemoryTerminalSession(
            write: { [weak callbackBridge] data in
                callbackBridge?.send(data)
            },
            resize: { [weak callbackBridge] viewport in
                callbackBridge?.resize(viewport)
            },
            suppressesPixelOnlyResizes: true)
        // Font size rides the controller's per-session configuration rather
        // than the surface's one-shot option, so later changes reach the live
        // surface through the same path the initial value took.
        let clampedFontSize = TerminalZoomSettings.clamped(fontSize)
        terminalController = Self.acquireController(
            theme: theme,
            fontSize: clampedFontSize,
            fontFamily: fontFamily)
        appliedTheme = theme
        appliedFontSize = clampedFontSize
        appliedFontFamily = fontFamily
        super.init(frame: frame)
        // The view is its own surface delegate so orphan-layer cleanup runs
        // wherever the view is used, not only under the SwiftUI representable.
        delegate = self
        pasteConfiguration = UIPasteConfiguration(forAccepting: String.self)
        inputAccessoryItems = []
        configuration = TerminalSurfaceOptions(backend: .inMemory(terminalSession))
        controller = terminalController
        callbackBridge.isSizeReportCurrent = { [weak self] columns, rows in
            guard let self, hasTerminalGridMetrics else { return true }
            return terminalGridSize.columns == columns && terminalGridSize.rows == rows
        }
        callbackBridge.onReliableInput = { [weak self] in
            self?.reliableInputDidBegin()
        }
        // A new grid moves where the output ends on screen (the keyboard, a
        // rotation, a pinch), and a server that keeps its own size, as Rex
        // does for a terminal another device sized, need not redraw for it.
        callbackBridge.onEngineResize = { [weak self] in
            self?.scheduleViewportSnapshot()
        }
        callbackBridge.onReturnedToLive = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.reportCurrentGridIfNeeded()
            }
        }
        observeModeSource()
        observeInterfaceRotation()
        observeTraitTransitions()
        installTouchScrolling()
        installZoom()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func updateCallbacks(
        onSizeChanged: ((Int, Int) -> Void)?,
        onViewportTextChanged: ((String) -> Void)?,
        onSend: ((Data) -> Void)?,
        onScroll: ((Data, Int) -> Void)?,
        onPaste: ((String, Bool) -> Void)?,
        canDeliverSizeReport: (() -> Bool)? = nil
    ) {
        callbackBridge.onSizeChanged = onSizeChanged
        callbackBridge.canDeliverSizeReport = canDeliverSizeReport
        if onSizeChanged == nil {
            callbackBridge.clearDeliveredGridSize()
        }
        callbackBridge.onViewportTextChanged = onViewportTextChanged
        callbackBridge.onSend = onSend
        callbackBridge.onScroll = onScroll
        callbackBridge.onPaste = onPaste
    }

    @discardableResult
    func applyTheme(_ theme: TerminalTheme) -> Bool {
        guard theme != appliedTheme else { return false }
        let accepted = terminalController.setTheme(theme)
        let matchesShared = terminalController === Self.sharedController && Self.sharedControllerTheme == theme
        guard accepted || matchesShared else { return false }
        if accepted, terminalController === Self.sharedController {
            Self.sharedControllerTheme = theme
        }
        appliedTheme = theme
        syncHistoryScrollMetrics()
        return true
    }

    @discardableResult
    func applyFontSize(_ fontSize: Float) -> Bool {
        let clamped = TerminalZoomSettings.clamped(fontSize)
        guard !isApplyingFont, clamped != appliedFontSize else { return false }
        let current = fittedFontSize ?? appliedFontSize
        if abs(clamped - current) >= Self.fontTolerance {
            let accepted = setFont(size: clamped, family: appliedFontFamily)
            let matchesShared = terminalController === Self.sharedController
                && Self.sharedControllerFont?.size == clamped
                && Self.sharedControllerFont?.family == appliedFontFamily
            guard accepted || matchesShared else { return false }
        }
        appliedFontSize = clamped
        fittedFontSize = nil
        requestFit()
        syncHistoryScrollMetrics()
        return true
    }

    func applyHostColumnCap(_ cap: Int?) {
        guard cap != hostColumnCap else { return }
        hostColumnCap = cap
        requestFit()
    }

    private static let fontTolerance: Float = 0.01

    // Updating Ghostty's config can deliver multiple grid measurements before the
    // setter returns. Consume the latest one only after the caller commits its state.
    private func setFont(size: Float, family: String?) -> Bool {
        guard !isApplyingFont else { return false }
        isApplyingFont = true
        let oldWidth = cellPixels?.width
        let accepted = writeTerminalFont(size, family)
        isApplyingFont = false
        guard accepted else { return false }
        if terminalController === Self.sharedController {
            Self.sharedControllerFont = (size, family)
        }
        widthBeforeFontChange = oldWidth
        if cellPixels?.width == oldWidth {
            // A resize action during update_config can still describe the old cell.
            awaitFitMetrics()
        } else {
            finishFitMetrics()
        }
        return true
    }

    private func requestFit() {
        guard !fitQueued, hostColumnCap != nil || fittedFontSize != nil else { return }
        fitQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            fitQueued = false
            fitToHostColumns()
        }
    }

    /// Fits the Host's full row inside the drawable width. The user's font is
    /// the floor; when it cannot fit, the engine reports its own grid to the Host.
    private func fitToHostColumns() {
        guard !isApplyingFont, !isAwaitingFitMetrics, let cellPixels, bounds.width > 0 else { return }
        let viewPixels = gridPointMapper.drawableWidthPixels
        guard viewPixels > 0 else { return }
        let current = fittedFontSize ?? appliedFontSize
        let key = [viewPixels, hostColumnCap ?? 0, Int(appliedFontSize * 100)]
        if fitAttempt.key != key { fitAttempt = FitAttempt(key: key) }
        guard !fitAttempt.holdsBase, fitAttempt.steps < Self.fitStepLimit else { return }
        var next = TerminalWidthFit.fontSize(
            base: appliedFontSize, current: current, cellPixels: cellPixels.width,
            viewPixels: viewPixels, cap: hostColumnCap)
        guard abs(next - current) >= Self.fontTolerance else { return }
        // Never compound a zoom using the measurement from before its write.
        // If a shrink still reports an oversized cell, the font may rasterize
        // both sizes to the same pitch. Return to the base and let the Host
        // receive the engine's local grid. Keep the last step for that return.
        let holdBase = fitAttempt.lastCell == cellPixels.width || fitAttempt.steps == Self.fitStepLimit - 1
        if holdBase {
            guard next < current else { return }
            next = appliedFontSize
        }
        let now = ContinuousClock.now
        recentFits.removeAll { $0.duration(to: now) >= .seconds(1) }
        if recentFits.count >= Self.fitStepLimit, let oldest = recentFits.first {
            if rateLimitRetry == nil {
                RecentSpans.note("terminal.widthFit.rateLimited")
                rateLimitRetry = Task { [weak self] in
                    try? await Task.sleep(until: oldest.advanced(by: .seconds(1)), clock: .continuous)
                    guard let self, !Task.isCancelled else { return }
                    rateLimitRetry = nil
                    requestFit()
                }
            }
            return
        }
        recentFits.append(now)
        guard setFont(size: next, family: appliedFontFamily) else { return }
        fitAttempt.steps += 1
        fitAttempt.holdsBase = holdBase
        fitAttempt.lastCell = self.cellPixels?.width == cellPixels.width ? cellPixels.width : nil
        if fitAttempt.steps == Self.fitStepLimit { RecentSpans.note("terminal.widthFit.stepLimit") }
        fittedFontSize = next == appliedFontSize ? nil : next
    }

    private func awaitFitMetrics() {
        isAwaitingFitMetrics = true
        fitRecheck?.cancel()
        fitRecheck = Task { [weak self] in
            try? await Task.sleep(for: Self.fitRecheckDelay)
            guard let self, !Task.isCancelled else { return }
            self.isAwaitingFitMetrics = false
            self.fitToHostColumns()
        }
    }

    private func finishFitMetrics() {
        guard !isApplyingFont else { return }
        if isAwaitingFitMetrics, cellPixels?.width == widthBeforeFontChange { return }
        if cellPixels?.width != fitAttempt.lastCell { fitAttempt.lastCell = nil }
        fitRecheck?.cancel()
        fitRecheck = nil
        isAwaitingFitMetrics = false
        requestFit()
    }

    @discardableResult
    func applyFontFamily(_ family: String?) -> Bool {
        guard family != appliedFontFamily,
            setFont(size: fittedFontSize ?? appliedFontSize, family: family)
        else {
            return false
        }
        appliedFontFamily = family
        fitAttempt = FitAttempt()
        syncHistoryScrollMetrics()
        return true
    }

    /// Caps Ghostty's per-surface scrollback allocation (1 MB vs Ghostty's 10 MB default)
    /// so retained terminals stay well within iOS Jetsam limits.
    private static let scrollbackLimitBytes = 1 * 1024 * 1024

    /// ghostty treats `font-family` as a set that repeated values append to,
    /// so switching fonts has to clear it with an empty value first or the
    /// old family stays in the fallback chain ahead of the new one.
    private static func terminalConfiguration(size: Float, family: String?) -> TerminalConfiguration {
        // These surfaces forward keys to a remote application. Host shortcuts
        // (paste, zoom, selection) are handled by UIKit/Heeler, so Ghostty's
        // desktop bindings must not intercept the shared keyboard's chords.
        var configuration = TerminalConfiguration()
            .custom("keybind", "clear")
            .custom("scrollback-limit", "\(scrollbackLimitBytes)")
            .fontSize(size)
            .fontFamily("")
        if let family {
            configuration = configuration.fontFamily(family)
        }
        return configuration
    }

    /// Applies a zoom the user performed on this terminal and reports it, so
    /// the global setting follows the gesture instead of fighting it.
    private func zoom(to fontSize: Float) {
        guard applyFontSize(fontSize) else { return }
        onFontSizeChanged?(appliedFontSize)
    }

    /// Output handed straight to the surface, as tests do: it counts toward the
    /// surface's modes on its way in. A feed uses ``receiveTracked(_:)``.
    func receive(_ data: Data) {
        modeSource.receive(data)
        receiveTracked(data)
    }

    func receiveTracked(_ data: Data) {
        if !historyScrollView.isDirectMode {
            terminalSession.receive(data)
        }
        scheduleViewportSnapshot()
    }

    /// A remounted surface takes over modes already set, which its
    /// ``onAlternateScreenChange`` listener has not read yet.
    func adoptModes(_ modes: TerminalModeSource) {
        guard modes !== modeSource else { return }
        modeSource.onScrollModesChange = nil
        modeSource = modes
        observeModeSource()
        onAlternateScreenChange?()
    }

    private func observeModeSource() {
        modeSource.onScrollModesChange = { [weak self] in
            self?.onAlternateScreenChange?()
        }
    }

    /// Whether the remote application currently has the alternate screen
    /// active (DECSET 47 / 1047 / 1049). Read by ``TerminalScrollControl``.
    var isAlternateScreen: Bool { modeTracker.isAlternateScreen }

    /// Whether the remote application asked for mouse reporting. Only then can
    /// a scroll step reach its own history: without it, `applyScroll` falls
    /// back to cursor keys, which a non-TUI application reads as input rather
    /// than as scrolling. Read by ``TerminalScrollControl``. `refs #268`.
    var remoteTracksMouse: Bool { modeTracker.tracksMouse }

    /// Rows the grid currently shows, or nil until the surface has reported
    /// real metrics. The jump control sizes its scroll steps from this: a step
    /// larger than the viewport would move content past without it ever being
    /// rendered, and a message in that gap would be skipped. `refs #268`.
    var viewportRows: Int? {
        hasTerminalGridMetrics ? terminalGridSize.rows : nil
    }

    /// Viewport reads are supplemental to raw-stream discovery. Ghostty
    /// parses host output off-main, so coalescing briefly lets redraw bursts
    /// settle without making terminal rendering wait on link collection.
    private func readCurrentViewportText() -> String? {
        if historyScrollView.isDirectMode, let direct = historyScrollView.liveViewportText() {
            return direct
        }
        return terminalSession.readViewportText()
    }

    func reportViewportText() {
        guard callbackBridge.onViewportTextChanged != nil else { return }
        guard let text = readCurrentViewportText() else { return }
        dialogInteraction?.refresh(text)
        callbackBridge.viewportTextDidChange(text)
    }

    /// Reports the viewport on the next turn rather than after output's
    /// settling delay, for a kept surface handed to a new screen: it shows
    /// what it has already parsed, and output still arriving schedules its
    /// own report. The next turn keeps the read out of the SwiftUI update
    /// that handed the surface over.
    func reportViewportTextSoon() {
        scheduleViewportSnapshot(after: .zero)
    }

    deinit {
        viewportSnapshotTask?.cancel()
        rotationRedrawTask?.cancel()
        touchScrollMomentumDisplayLink?.invalidate()
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
        }
    }

    private func observeInterfaceRotation() {
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileInterfaceOrientationIfChanged(force: false)
            }
        }
    }

    private var currentInterfaceOrientation: UIInterfaceOrientation? {
        guard let scene = window?.windowScene else { return nil }
        let orientation: UIInterfaceOrientation
        if #available(iOS 26, *) {
            orientation = scene.effectiveGeometry.interfaceOrientation
        } else {
            orientation = scene.interfaceOrientation
        }
        return orientation == .unknown ? nil : orientation
    }

    private func observeTraitTransitions() {
        registerForTraitChanges([
            UITraitHorizontalSizeClass.self,
            UITraitVerticalSizeClass.self,
            UITraitDisplayScale.self,
        ]) { (view: HeelerTerminalView, _) in
            guard view.window != nil else { return }
            view.scheduleTransitionReconcile()
        }
    }

    /// Detects portrait/landscape transitions (via `UIDevice` or `windowScene`)
    /// and schedules post-animation refit + Ghostty surface redraw + Host grid
    /// delivery so rotating the device fits the terminal without switching agents.
    private func reconcileInterfaceOrientationIfChanged(force: Bool) {
        guard let orientation = currentInterfaceOrientation else { return }
        let changed = lastInterfaceOrientation != nil && lastInterfaceOrientation != orientation
        lastInterfaceOrientation = orientation
        guard changed || force else { return }
        scheduleTransitionReconcile()
    }

    /// Reconciles Ghostty layout, layer scale, and Host grid delivery across
    /// screen switches (e.g. foldable cover ↔ inner display), size-class transitions,
    /// and rotations whose animations outlast the initial 150 ms resize deferral.
    private func scheduleTransitionReconcile() {
        fitAttempt = FitAttempt()
        surfaceScaleSettle = TerminalSurfaceScaleSettle()
        rotationRedrawTask?.cancel()
        rotationRedrawTask = Task { @MainActor [weak self] in
            var elapsed: TimeInterval = 0
            for delay in [0.18, 0.45, 0.85] {
                try? await Task.sleep(for: .seconds(delay - elapsed))
                elapsed = delay
                guard !Task.isCancelled, let self, self.window != nil,
                      self.bounds.width > 0, self.bounds.height > 0
                else { return }
                self.setNeedsLayout()
                self.layoutIfNeeded()
                self.fitToSize()
                self.setNeedsDisplay()
                self.layer.setNeedsDisplay()
                self.requestFit()
                self.syncHistoryScrollMetrics()
                self.callbackBridge.clearDeliveredGridSize()
                self.reportCurrentGridIfNeeded()
            }
        }
    }

    private func scheduleViewportSnapshot(after delay: Duration = .milliseconds(250)) {
        guard callbackBridge.onViewportTextChanged != nil else {
            viewportSnapshotTask?.cancel()
            viewportSnapshotTask = nil
            viewportSnapshotDeadline = nil
            hasPendingViewportSnapshot = false
            return
        }
        guard window != nil else {
            hasPendingViewportSnapshot = true
            viewportSnapshotTask?.cancel()
            viewportSnapshotTask = nil
            viewportSnapshotDeadline = nil
            return
        }
        let target = ContinuousClock.now + delay
        if delay == .zero {
            viewportSnapshotDeadline = target
        } else if let existing = viewportSnapshotDeadline {
            if target > existing {
                viewportSnapshotDeadline = target
            }
        } else {
            viewportSnapshotDeadline = target
        }
        guard viewportSnapshotTask == nil else { return }
        viewportSnapshotTask = Task { @MainActor [weak self] in
            await self?.runViewportSnapshotLoop()
        }
    }

    private func runViewportSnapshotLoop() async {
        defer {
            viewportSnapshotTask = nil
            viewportSnapshotDeadline = nil
        }
        while !Task.isCancelled, let deadline = viewportSnapshotDeadline {
            let remaining = deadline - ContinuousClock.now
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
                continue
            }
            viewportSnapshotDeadline = nil
            guard !Task.isCancelled else { return }
            guard window != nil else {
                hasPendingViewportSnapshot = true
                return
            }
            hasPendingViewportSnapshot = false
            reportViewportText()
        }
    }

    /// Takes over the keyboard from the terminal this one replaced.
    ///
    /// The keyboard must not drop between the two: it carries the switcher, so
    /// a dip would make every switch flash the row the user is switching from.
    /// So the surface claims first responder in the same pass it reaches the
    /// window — and freezes its grid until UIKit has settled the keyboard,
    /// because Ghostty's first viewport report on a fresh surface carries a
    /// zero cell size. Measured against that half-built grid, the surface
    /// draws a band shorter than the view and leaves an unpainted strip above
    /// the toolbar.
    private func inheritKeyboard() {
        guard raisesKeyboardWhenReady, window != nil else { return }
        raisesKeyboardWhenReady = false
        // A keyboard that never left reports no did-show, only a frame change.
        beginKeyboardTransitionLayoutDeferral(endsOnFrameChange: true)
        holdingViewChainUntilNextTurn { raiseKeyboard() }
        // Only a first responder is handed the settle signal that ends this
        // freeze (see `notificationSettlesOwnKeyboard`), so a claim UIKit
        // refused leaves nothing that can end it: the grid stays frozen and
        // `layoutSubviews` stays suppressed until the wall-clock leash fires.
        // No keyboard is coming, so end it here on the same terms the leash
        // would have — thawing rather than cancelling, because the surface's
        // first grid still has to reach the Host.
        if !isFirstResponder {
            finishKeyboardTransitionLayout(handoffOutcome: .cancelled)
        }
    }

    /// Raises the keyboard, and records that the user wants it up.
    func requestKeyboard() {
        guard isLocalInputEnabled else { return }
        if activeKeyboardHandoffID == nil {
            finishKeyboardTransitionLayout(handoffOutcome: .cancelled)
        }
        raiseKeyboard()
    }

    /// Transfers an already-visible keyboard to this terminal without
    /// exposing the intermediate layouts UIKit publishes between responders.
    @discardableResult
    func requestKeyboardHandoff(id: UUID) -> Bool {
        guard isLocalInputEnabled, window != nil else { return false }
        activeKeyboardHandoffID = id
        beginKeyboardTransitionLayoutDeferral(endsOnFrameChange: true)
        raiseKeyboard()
        guard isFirstResponder else {
            cancelKeyboardTransitionLayoutDeferral()
            return false
        }
        return true
    }

    private func raiseKeyboard() {
        responderGate.beginUserDrivenChange(wantsKeyboard: true)
        defer { responderGate.endUserDrivenChange() }
        _ = becomeFirstResponder()
    }

    /// Takes the keyboard down on the user's behalf. This is the *only* way
    /// the keyboard goes away for good: a plain `resignFirstResponder()` is
    /// something UIKit does on its own (backgrounding, a sheet taking focus)
    /// and must stay recoverable.
    ///
    /// Only the first responder may release it. A surface whose keyboard
    /// another responder has already taken over is not first responder any
    /// more, yet resigning it still tears the keyboard down on iOS 27 —
    /// traced on an iPhone 17 Pro Max: a replaced Shell Terminal surface
    /// released its keyboard a turn after its replacement had claimed it,
    /// and the keyboard dropped under the new owner and rose again. The
    /// intent is still recorded, so the surface stays down if it returns.
    @discardableResult
    func dismissKeyboard() -> Bool {
        responderGate.beginUserDrivenChange(wantsKeyboard: false)
        defer { responderGate.endUserDrivenChange() }
        guard isFirstResponder else { return false }
        return resignFirstResponder()
    }

    func setLocalInputEnabled(_ isEnabled: Bool) {
        guard isLocalInputEnabled != isEnabled else { return }
        isLocalInputEnabled = isEnabled
        if !isEnabled {
            cancelKeyboardTransitionLayoutDeferral()
        }
        if !isEnabled, isFirstResponder {
            _ = dismissKeyboard()
        }
    }

    func setRemoteScrollEnabled(_ isEnabled: Bool) {
        isRemoteScrollEnabled = isEnabled
        if !canScrollCurrentScreen {
            stopTouchScrollMomentum()
            touchScrollAccumulator.reset()
        }
    }

    private var canScrollCurrentScreen: Bool {
        isRemoteScrollEnabled || (!modeTracker.isAlternateScreen && !modeTracker.tracksMouse)
    }

    /// Ends local input for a surface leaving the stage or being replaced,
    /// without resigning first responder on the spot.
    ///
    /// `TerminalSurfaceRetention` retires a surface from inside
    /// `makeUIView`, which SwiftUI runs during its attribute-graph update.
    /// Resigning there makes UIKit look for the next responder and ask the
    /// hosting view `canBecomeFirstResponder`, which re-enters the graph and
    /// aborts in AttributeGraph (crash seen live on iOS 27 while switching
    /// between an Agent and a Workspace terminal). Input is refused at once;
    /// the responder itself is released on the next run-loop turn, and only
    /// if nothing re-enabled the surface in between.
    ///
    /// `keepingKeyboard` is the surface leaving for a screen that takes the
    /// keyboard over: it must not resign at all, or the keyboard drops before
    /// the destination can claim it. Leaving the window ends its responder
    /// status regardless, and the destination's claim moves the keyboard
    /// across without a hide.
    func retireLocalInput(keepingKeyboard: Bool = false) {
        setLocalInputEnabledWithoutResigning(false)
        guard !keepingKeyboard else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !isLocalInputEnabled else { return }
            _ = dismissKeyboard()
        }
    }

    private func setLocalInputEnabledWithoutResigning(_ isEnabled: Bool) {
        guard isLocalInputEnabled != isEnabled else { return }
        isLocalInputEnabled = isEnabled
        if !isEnabled {
            cancelKeyboardTransitionLayoutDeferral()
        }
    }

    func setTextInputStyle(_ style: TerminalTextInputStyle) {
        guard textInputStyle != style else { return }
        textInputStyle = style
        applyInputAssistantStyle()
    }

    func installInputAssistantStyle() {
        defaultLeadingAssistantGroups = inputAssistantItem.leadingBarButtonGroups
        defaultTrailingAssistantGroups = inputAssistantItem.trailingBarButtonGroups
        applyInputAssistantStyle()
    }

    private func applyInputAssistantStyle() {
        switch textInputStyle {
        case .terminal:
            inputAssistantItem.leadingBarButtonGroups = []
            inputAssistantItem.trailingBarButtonGroups = []
        case .naturalLanguage:
            inputAssistantItem.leadingBarButtonGroups = defaultLeadingAssistantGroups ?? []
            inputAssistantItem.trailingBarButtonGroups = defaultTrailingAssistantGroups ?? []
        }
    }

    func requestPaste(_ text: String?) {
        guard isLocalInputEnabled, let text else { return }
        reliableInputDidBegin()
        recordCommittedText(text)
        callbackBridge.paste(text, bracketed: usesBracketedPaste)
    }

    /// Soft-keyboard Return arrives here as `"\n"` (UIKeyInput). Direct Input
    /// and Shell treat Enter as PTY CR (`0x0D`), matching shortcut Enter and
    /// `AgentQuickKey.enter` — not LF.
    override func insertText(_ text: String) {
        synchronizeTextSession()
        dialogInteraction?.clear()
        guard isLocalInputEnabled else { return }
        if consumeMatchingInsertEcho(text) {
            return
        }
        if applyArmedModifiers(toInsertedText: text) {
            return
        }
        if applyKoreanComposition(text) {
            return
        }
        if text == "\n" {
            // Ghostty sends Return as a key, which ends the line without
            // telling UIKit; the keyboard must not keep it as context.
            inputDelegate?.textWillChange(self)
            recordCommittedText(text)
            super.insertText("\r")
            inputDelegate?.textDidChange(self)
            return
        }
        commitText(text)
    }

    /// Ghostty's own `replace` inserts without removing the range. Ranges
    /// ending at the caret are erased with one Backspace per character, which
    /// is what a remote line editor understands.
    override func replace(_ range: UITextRange, withText text: String) {
        guard isLocalInputEnabled else { return }
        synchronizeTextSession()
        if let edit = range as? TerminalInputTextRange {
            guard edit.epoch == documentEpoch else { return }
            if replaceCmuxSuffix(NSRange(location: edit.location, length: edit.length), with: text, starting: true) { return }
        }
        guard markedTextRange == nil,
              let range = range as? TerminalInputTextRange,
              range.location >= 0, range.length >= 0, range.location <= textInputStorage.utf16.count,
              range.length <= textInputStorage.utf16.count - range.location,
              range.location + range.length == textInputSelection.location
        else {
            recordCommittedText(text)
            super.replace(range, withText: text)
            return
        }
        let replaced = NSRange(location: range.location, length: range.length)
        let replacedText = (textInputStorage as NSString).substring(with: replaced)

        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        for _ in replacedText {
            super.deleteBackward()
        }
        deleteFromTextInputStorage(in: replaced)
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)

        if !text.isEmpty {
            commitText(text)
        }
    }

    override func unmarkText() {
        if let markedTextRange, let committed = text(in: markedTextRange) {
            recordCommittedText(committed)
        }
        super.unmarkText()
    }

    /// Ghostty brackets the send with `textWillChange`/`textDidChange`.
    private func commitText(_ text: String) {
        if replaceCmuxSuffix(textInputSelection, with: text, starting: textInputSelection.length > 0) { return }
        recordCommittedText(text)
        super.insertText(text)
    }

    override func deleteBackward() {
        synchronizeTextSession()
        dialogInteraction?.clear()
        if consumeMatchingBackspaceEcho() {
            return
        }
        guard isLocalInputEnabled else { return }

        // Ghostty already synchronizes marked-text deletion with UIKit. Raw
        // terminal deletion also changes the remote document, so it must send
        // the same notifications or the software keyboard stops key repeat.
        guard markedTextRange == nil else {
            super.deleteBackward()
            return
        }

        guard let deletionRange = textInputDeletionRange() else {
            koreanResyllabification.reset()
            super.deleteBackward()
            return
        }
        if replaceCmuxSuffix(deletionRange, with: "", starting: textInputSelection.length > 0) { return }
        trackKoreanDeletion(in: deletionRange)

        // The Korean keyboard composes by selecting the trailing syllables it
        // is rebuilding and deleting them in one call ("지ㅇ" + ㅜ → select 2,
        // delete, insert "지", "우"). The PTY holds one cell per character, so
        // it needs one Backspace per deleted character, not one per call.
        let deletedCharacters = (textInputStorage as NSString)
            .substring(with: deletionRange).count
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        deleteFromTextInputStorage(in: deletionRange)
        for _ in 0..<max(deletedCharacters, 1) {
            super.deleteBackward()
        }
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
    }

    /// Only UIKit's unmarked, single-line suffix belongs to a remote replacement.
    /// A lone insertion uses Ghostty unless it continues an open correction.
    private func replaceCmuxSuffix(_ range: NSRange, with text: String, starting: Bool) -> Bool {
        guard !isKoreanTextInput, markedTextRange == nil, let inputController,
              inputController.liveCmuxPane != nil, NSMaxRange(textInputSelection) == textInputStorage.utf16.count,
              range.location >= 0, range.length >= 0, range.location <= textInputStorage.utf16.count,
              range.length == textInputStorage.utf16.count - range.location,
              let suffix = Range(range, in: textInputStorage) else { return false }
        let updated = textInputStorage.replacingCharacters(in: suffix, with: text)
        guard inputController.replaceText(from: textInputStorage, to: updated, starting: starting) else { return false }
        reliableInputDidBegin()
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        textInputStorage = updated
        textInputSelection = NSRange(location: updated.utf16.count, length: 0)
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
        return true
    }

    private func recordCommittedText(_ text: String) {
        let storage = NSMutableString(string: textInputStorage)
        storage.replaceCharacters(in: textInputSelection, with: text)
        textInputStorage = storage as String

        if let lineBreak = textInputStorage.rangeOfCharacter(
            from: .newlines, options: .backwards)
        {
            textInputStorage = String(textInputStorage[lineBreak.upperBound...])
        }
        textInputSelection = NSRange(
            location: textInputStorage.utf16.count,
            length: 0)
    }

    // MARK: Korean composition

    private var isKoreanTextInput: Bool {
        textInputMode?.primaryLanguage?.hasPrefix("ko") == true
    }

    private var isCaretAtEndOfTextInput: Bool {
        markedTextRange == nil
            && textInputSelection.length == 0
            && textInputSelection.location == textInputStorage.utf16.count
    }

    /// Rewrites a Korean keyboard commit the way a text view would compose it
    /// ("하" + "ㄴ" → "한", "핫" + "ㅔ" → "하세"), replacing the trailing
    /// syllable on the PTY. Returns true when the commit was handled.
    private func applyKoreanComposition(_ text: String) -> Bool {
        guard isKoreanTextInput, isCaretAtEndOfTextInput else {
            koreanResyllabification.reset()
            return false
        }

        switch koreanResyllabification.consumeInsertion(text) {
        case .prefixReinserted:
            return false
        case let .replacement(edit):
            let replaced = String(textInputStorage.suffix(edit.charactersToDelete))
            guard edit.charactersToDelete <= textInputStorage.count,
                  edit.textToInsert.hasPrefix(replaced)
            else { return false }
            replaceTrailingTextInput(edit.charactersToDelete, with: edit.textToInsert)
            return true
        case .noMatch:
            break
        }

        guard text.count == 1, let jamo = text.first,
              let previous = textInputStorage.last
        else { return false }
        if HangulInput.vowelIndexByJamo[jamo] != nil,
           let edit = HangulInput.resyllabificationEdit(base: previous, followingVowel: jamo)
        {
            replaceTrailingTextInput(edit.charactersToDelete, with: edit.textToInsert)
            return true
        }
        if let composed = HangulInput.composeCompoundVowel(base: previous, followingVowel: jamo)
            ?? HangulInput.finalIndexByJamo[jamo].flatMap({
                HangulInput.composeSyllable(base: previous, finalIndex: $0)
            })
            ?? HangulInput.composeDoubleFinal(base: previous, consonant: jamo)
        {
            replaceTrailingTextInput(1, with: String(composed))
            return true
        }
        return false
    }

    /// Records a selection delete that may open the keyboard's
    /// resyllabification sequence (delete → prefix reinsert → syllable).
    private func trackKoreanDeletion(in range: NSRange) {
        guard isKoreanTextInput, markedTextRange == nil,
              range.length > 0,
              NSMaxRange(range) == textInputStorage.utf16.count
        else {
            koreanResyllabification.reset()
            return
        }
        koreanResyllabification.begin(
            deletedText: (textInputStorage as NSString).substring(with: range))
    }

    /// Deletes `count` trailing characters (one Backspace each) and sends
    /// `text` in their place, keeping the document in step with the PTY.
    private func replaceTrailingTextInput(_ count: Int, with text: String) {
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        for _ in 0..<count {
            guard let range = textInputDeletionRange() else { break }
            deleteFromTextInputStorage(in: range)
            super.deleteBackward()
        }
        commitText(text)
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
    }

    /// App-owned keys and snippets reach the pane past this document, so the
    /// line the keyboard knew about no longer describes what precedes the
    /// remote cursor.
    func forgetTypedLine() {
        documentEpoch &+= 1
        koreanResyllabification.reset()
        guard !textInputStorage.isEmpty else { return }
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        textInputStorage = ""
        textInputSelection = NSRange(location: 0, length: 0)
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
    }

    private func textInputDeletionRange() -> NSRange? {
        let storage = NSMutableString(string: textInputStorage)
        if textInputSelection.length > 0 {
            return textInputSelection
        }
        guard textInputSelection.location > 0 else { return nil }
        return storage.rangeOfComposedCharacterSequence(
            at: textInputSelection.location - 1)
    }

    private func deleteFromTextInputStorage(in deletionRange: NSRange) {
        let storage = NSMutableString(string: textInputStorage)
        storage.deleteCharacters(in: deletionRange)
        textInputStorage = storage as String
        textInputSelection = NSRange(location: deletionRange.location, length: 0)
    }

    private var pastesAttachment: Bool {
        onPasteMedia != nil
            && ClipboardAttachment.canPasteInTextView(
                types: clipboard.types(),
                hasImages: clipboard.hasImages(),
                hasStrings: clipboard.hasStrings())
    }

    override func paste(_ sender: Any?) {
        guard isLocalInputEnabled else { return }
        if pastesAttachment, let onPasteMedia {
            for item in clipboard.attachments() {
                onPasteMedia(item)
            }
            return
        }
        guard let text = clipboard.string() else { return }

        // The keyboard's clipboard suggestion invokes this standard action
        // directly, bypassing Ghostty's text-input handler. Tell UIKit about
        // the external document change or the IME keeps its pre-paste context
        // and subsequent phonetic input can remain Latin marked text.
        inputDelegate?.textWillChange(self)
        requestPaste(text)
        inputDelegate?.textDidChange(self)
    }

    override func touchMenuItems(for context: TerminalTouchMenuContext) -> [UIMenuElement] {
        hostPasteMenuItems(super.touchMenuItems(for: context), selecting: false)
    }

    override func touchSelectionMenuItems(
        for context: TerminalTouchSelectionMenuContext
    ) -> [UIMenuElement] {
        hostPasteMenuItems(super.touchSelectionMenuItems(for: context), selecting: true)
    }

    private func hostPasteMenuItems(
        _ items: [UIMenuElement], selecting: Bool
    ) -> [UIMenuElement] {
        // The upstream action bypasses paste(_:), including host routing and
        // the input gate, and can paste a device-local image path into SSH.
        let identifier = UIAction.Identifier("terminal.paste")
        var items = items.filter { ($0 as? UIAction)?.identifier != identifier }
        if canPerformAction(#selector(paste(_:)), withSender: nil) {
            let paste = UIAction(
                title: String(localized: "Paste"),
                image: UIImage(systemName: "doc.on.clipboard"),
                identifier: identifier
            ) { [weak self] _ in
                guard let self, self.isLocalInputEnabled else { return }
                self.dismissInlineSelection()
                self.paste(nil)
            }
            items.insert(paste, at: selecting ? 1 : 0)
        }
        return items
    }

    private func dismissInlineSelection() {
        // 2.2 has no public dismiss-selection action. This clears its overlay
        // and edit menu, then restores the native selection gestures.
        usesInlineTextSelection = false
        usesInlineTextSelection = true
    }

    private var hasInlineSelection: Bool {
        // In the pinned 2.2 API, only an inline range disables Select while
        // leaving Select All available. Copy also sees pointer selections,
        // which must not admit a remote click while local input is disabled.
        usesInlineTextSelection
            && super.canPerformAction(#selector(selectAll(_:)), withSender: nil)
            && !super.canPerformAction(#selector(select(_:)), withSender: nil)
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard isLocalInputEnabled else { return }
        for provider in itemProviders where provider.canLoadObject(ofClass: NSString.self) {
            provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                guard let text = object as? String else { return }
                Task { @MainActor [weak self] in
                    self?.requestPaste(text)
                }
            }
            return
        }
        guard let onPasteMedia else { return }
        for provider in itemProviders where ClipboardImageSelection.providerHasImage(provider) {
            onPasteMedia(.image(ClipboardImageSelection.fromItemProvider(provider)))
        }
    }

    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        isLocalInputEnabled
            && itemProviders.contains {
                $0.canLoadObject(ofClass: NSString.self)
                    || (onPasteMedia != nil && ClipboardImageSelection.providerHasImage($0))
            }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return isLocalInputEnabled && (clipboard.hasStrings() || pastesAttachment)
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func reloadInputViews() {
        inputViewRebuildCount += 1
        super.reloadInputViews()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        guard !defersLayoutForKeyboardTransition else { return }
        setNeedsLayout()
        if window != nil && bounds.width > 0 && bounds.height > 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.layoutIfNeeded()
                self.reportCurrentGridIfNeeded()
            }
        }
    }

    override func layoutSubviews() {
        guard !defersLayoutForKeyboardTransition else { return }
        // Before Ghostty's layout, so the freeze is in force by the time the
        // pass reports its grid.
        reconcileInterfaceOrientationIfChanged(force: false)
        deferGridReportsForWindowResize()
        super.layoutSubviews()
        historyScrollView.frame = bounds
        bringSubviewToFront(historyScrollView)
        layoutCmuxSizeBadge()
        layoutHistoryFindButton()
        if let historyFindBar {
            bringSubviewToFront(historyFindBar)
        }
        reloadInputViewsAfterWindowResize()
        settleSurfaceScaleAfterResize()
    }

    /// Lays out again after a size change so Ghostty's layer scale is set once
    /// its renderer has rebuilt the surface; see ``TerminalSurfaceScaleSettle``.
    /// The follow-up goes through `layoutSubviews`, so the keyboard and window
    /// resize freezes still apply, and an unchanged grid reports nothing.
    private func settleSurfaceScaleAfterResize() {
        guard surfaceScaleSettle.boundsDidLayout(size: bounds.size) else { return }
        surfaceScaleSettleTask?.cancel()
        surfaceScaleSettleTask = Task { @MainActor [weak self] in
            var elapsed: TimeInterval = 0
            let delays = TerminalSurfaceScaleSettle.followUpDelays
            for (index, delay) in delays.enumerated() {
                try? await Task.sleep(for: .seconds(delay - elapsed))
                elapsed = delay
                guard !Task.isCancelled, let self, self.window != nil else { return }
                self.setNeedsLayout()
                self.layoutIfNeeded()
                self.fitToSize()
                if index == delays.count - 1 {
                    self.callbackBridge.clearDeliveredGridSize()
                }
                self.reportCurrentGridIfNeeded()
            }
        }
    }

    /// Reconciles the Host's view of the grid when Ghostty already updated
    /// `terminalGridSize` while callbacks were detached or during an animated
    /// window/screen transition without emitting an asynchronous engine resize.
    func reportCurrentGridIfNeeded() {
        guard callbackBridge.onSizeChanged != nil,
              callbackBridge.gridReportPhase == .live,
              !defersLayoutForKeyboardTransition,
              hasTerminalGridMetrics,
              let current = measuredGrid,
              current != callbackBridge.lastDeliveredGridSize
        else { return }
        callbackBridge.reportSettledSize(columns: current.columns, rows: current.rows)
    }

    /// Stage Manager live resize, like rotation, changes the window's size on
    /// consecutive frames, and Ghostty reports a PTY resize for every grid
    /// that passes by. Those reports go through the same freeze the keyboard
    /// handoff uses: held while the window keeps changing, then forwarded
    /// once, as the grid the window settled on. A keyboard or Composer
    /// animation over a cmux pane changes only this view's height, row by row,
    /// and goes through it too. Any other change that leaves the window's size
    /// alone, such as a split-view column, reports as before.
    private func deferGridReportsForWindowResize() {
        guard let windowSize = window?.bounds.size else { return }
        let windowResized = windowResizeTracker.windowDidLayout(size: windowSize)
        let heightAnimates = onlyHeightChangedSinceLastLayout()
            && observedCmuxPane != nil && callbackBridge.lastDeliveredGridSize != nil
        guard windowResized || heightAnimates else { return }
        // A freeze already holding (a keyboard settle still waiting to
        // report, or this burst's previous frame) keeps its deferred grid;
        // re-arming it would throw that grid away.
        if callbackBridge.gridReportPhase != .deferring {
            callbackBridge.beginSizeReportDeferral()
        }
        windowResizeGridIsPending = true
        if windowResized { scheduleTransitionReconcile() }
        keyboardGridReportTask?.cancel()
        let settleDelay = windowResized ? Self.windowResizeSettleDelay : Self.heightSettleDelay
        keyboardGridReportTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(settleDelay))
            guard !Task.isCancelled, let self else { return }
            keyboardGridReportTask = nil
            windowResizeGridIsPending = false
            if self.window != nil, self.bounds.width > 0, self.bounds.height > 0 {
                self.fitToSize()
            }
            if hasTerminalGridMetrics {
                // Ghostty reports a grid only when it changes, so a burst
                // that returns to a grid it already passed through produces
                // no final callback. The surface's synchronous metrics are
                // the grid the window settled on either way.
                callbackBridge.provideAuthoritativeDeferredSize(
                    columns: terminalGridSize.columns,
                    rows: terminalGridSize.rows)
            }
            callbackBridge.finishSizeReportDeferral()
        }
    }

    private func onlyHeightChangedSinceLastLayout() -> Bool {
        defer { lastLaidOutSize = bounds.size }
        guard let last = lastLaidOutSize, last.height > 0, bounds.height > 0 else { return false }
        return last.width == bounds.width && last.height != bounds.height
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let owner = "\(ObjectIdentifier(self))"
        if window == nil {
            DiagnosticsBreadcrumbs.clearTerminal(owner: owner)
            touchedCell = nil
            touchedPane = nil
            dialogInteraction?.detach()
            stopTouchScrollMomentum()
            responderGate.invalidateTouches()
            surfaceScaleSettleTask?.cancel()
            surfaceScaleSettleTask = nil
            rotationRedrawTask?.cancel()
            rotationRedrawTask = nil
            if windowResizeGridIsPending || callbackBridge.gridReportPhase != .live {
                keyboardGridReportTask?.cancel()
                keyboardGridReportTask = nil
                windowResizeGridIsPending = false
                callbackBridge.cancelSizeReportDeferral()
                callbackBridge.clearDeliveredGridSize()
            }
            if viewportSnapshotDeadline != nil || viewportSnapshotTask != nil {
                hasPendingViewportSnapshot = true
            }
            viewportSnapshotTask?.cancel()
            viewportSnapshotTask = nil
            viewportSnapshotDeadline = nil
        } else {
            DiagnosticsBreadcrumbs.setTerminal(owner)
            surfaceScaleSettle = TerminalSurfaceScaleSettle()
            callbackBridge.clearDeliveredGridSize()
            reconcileInterfaceOrientationIfChanged(force: false)
            inheritKeyboard()
            setNeedsLayout()
            if bounds.width > 0 && bounds.height > 0 {
                reportCurrentGridIfNeeded()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.bounds.width > 0, self.bounds.height > 0 else { return }
                self.layoutIfNeeded()
                self.fitToSize()
                self.reportCurrentGridIfNeeded()
            }
            scheduleTransitionReconcile()
            if hasPendingViewportSnapshot {
                scheduleViewportSnapshot(after: .zero)
            }
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let directTouches = Self.directTouchCount(in: touches)
        if directTouches > 0 {
            touchedPane = inputController?.liveCmuxPane
            touchedCell = nil
            touchedHistory = false
            if directTouches == 1, let touch = touches.first, let pane = touchedPane, pane.tracksMouse {
                touchedHistory = !atLiveEdge
                touchedCell = mouseCell(at: touch.location(in: self), in: pane)
            }
            // The native single tap waits for double/triple taps to fail.
            // Remember the halt until that decision, even after touches end.
            // Do not call `stopMomentumIfRunning()` here: UIScrollView catches its
            // own deceleration natively on touch-down so a follow-up swipe immediately
            // drives scrolling without cancelling `panGestureRecognizer`.
            touchStoppedMomentum = isTouchScrollMomentumRunning || historyScrollView.isDecelerating
            stopTouchScrollMomentum()
            touchScrollAccumulator.reset()
        }
        responderGate.directTouchesBegan(directTouches)
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Ghostty's touchesEnded is where its tap-to-dismiss resign fires, so
        // the touches stay counted until super returns.
        super.touchesEnded(touches, with: event)
        responderGate.directTouchesEnded(Self.directTouchCount(in: touches))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        responderGate.directTouchesEnded(Self.directTouchCount(in: touches))
    }

    private static func directTouchCount(in touches: Set<UITouch>) -> Int {
        touches.count { $0.type == .direct }
    }

    override func gestureRecognizerShouldBegin(
        _ gestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if gestureRecognizer is UIPanGestureRecognizer || gestureRecognizer is UIPinchGestureRecognizer {
            dialogInteraction?.clear()
        }
        if touchStoppedMomentum, gestureRecognizer !== inlineSelectionTap,
            gestureRecognizer is UITapGestureRecognizer || gestureRecognizer is UILongPressGestureRecognizer
        {
            return false
        }
        if gestureRecognizer === inlineSelectionPan {
            return hasInlineSelection || inlineSelectionPan?.numberOfTouches == 2
        }
        if gestureRecognizer === linkTapGesture {
            guard !touchStoppedMomentum, !hasInlineSelection else { return false }
            if historyScrollView.hasSelection { return true }
            let point = gestureRecognizer.location(in: self)
            if !historyScrollView.isViewingHistory, dialogInteraction?.handlesTap(at: point) == true {
                return false
            }
            return webURL(at: point) != nil || (onOpenHostMedia != nil && hostMediaPath(at: point) != nil)
        }
        if gestureRecognizer === historyScrollView.selectionLongPressGesture {
            return !touchStoppedMomentum && !hasInlineSelection && !historyScrollView.isHidden
        }
        if gestureRecognizer === touchScrollGesture {
            guard !usesNativeHistoryScroll else { return false }
            let velocity = touchScrollGesture.velocity(in: self)
            return !hasInlineSelection && abs(velocity.y) > abs(velocity.x)
        }
        if gestureRecognizer === inlineSelectionTap {
            guard !touchStoppedMomentum else { return false }
            if hasInlineSelection {
                return super.gestureRecognizerShouldBegin(gestureRecognizer)
            }
            let canClick = isLocalInputEnabled && (
                modeTracker.tracksMouse || modeTracker.isAlternateScreen
                    || keyboardActivationRegion.contains(gestureRecognizer.location(in: self)))
            guard canClick || (isRemoteScrollEnabled && inputController?.liveCmuxPane?.tracksMouse == true) else {
                // Close a menu on an inert output row or a read-only terminal
                // without a remote click. Do not reset selection gestures:
                // UIKit asks here before the double/triple tap has failed.
                DispatchQueue.main.async { [weak self] in
                    for case let menu as UIEditMenuInteraction in self?.interactions ?? [] {
                        menu.dismissMenu()
                    }
                }
                return false
            }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    private func reloadInputViewsAfterWindowResize() {
        guard let windowSize = window?.bounds.size else { return }
        defer { lastInputWindowSize = windowSize }
        guard let lastInputWindowSize, lastInputWindowSize != windowSize, isFirstResponder else {
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isFirstResponder else { return }
            UIView.performWithoutAnimation {
                self.reloadInputViews()
            }
        }
    }

    /// Ghostty synchronizes its grid and reports a PTY resize from every
    /// `layoutSubviews` pass, and a keyboard changing hands passes through
    /// several transient heights — both accessories ride the keyboard at once
    /// while it does. Each one would cost a full-screen TUI redraw, so the
    /// grid stays fixed until the keyboard has settled.
    ///
    /// Only a handoff needs this. An ordinary presentation or dismissal moves
    /// in one step, because the terminal sizes itself to the keyboard's own
    /// frame rather than through SwiftUI's two-stage avoidance — see
    /// ``TerminalKeyboardInset``.
    private func beginKeyboardTransitionLayoutDeferral(endsOnFrameChange: Bool = false) {
        keyboardGridReportTask?.cancel()
        keyboardGridReportTask = nil
        defersLayoutForKeyboardTransition = true
        keyboardTransitionEndsOnFrameChange = endsOnFrameChange
        didReloadInputViewsForKeyboardHandoff = false
        keyboardHandoffReloadIsScheduled = false
        keyboardTransitionCycleID = UUID()
        callbackBridge.beginSizeReportDeferral()
        keyboardTransitionFallbackTask?.cancel()
        let sleep = keyboardTransitionSleep
        keyboardTransitionFallbackTask = Task { @MainActor [weak self] in
            try? await sleep(Self.keyboardTransitionFallbackDelay)
            guard !Task.isCancelled else { return }
            self?.finishKeyboardTransitionLayout(handoffOutcome: .timedOut)
        }
    }

    private func scheduleGridReport(after delay: TimeInterval) {
        keyboardGridReportTask?.cancel()
        keyboardGridReportTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.keyboardGridReportTask = nil
            // This thaw forwards the authoritative grid, covering any window
            // resize the freeze had absorbed.
            self?.windowResizeGridIsPending = false
            self?.callbackBridge.finishSizeReportDeferral()
        }
    }

    /// The keyboard reached its end frame. An inherited keyboard never leaves,
    /// so this is the only settled signal it gets — there is no did-show to
    /// wait for. Show/hide notifications are process-wide and carry no scene
    /// ownership, so they cannot safely end a handoff. Whose keyboard it is,
    /// the caller answers from the end frame: only one that leaves the
    /// keyboard covering this terminal's own window may thaw the freeze
    /// (#157).
    func keyboardFrameDidSettle() {
        guard keyboardTransitionEndsOnFrameChange else { return }
        guard didReloadInputViewsForKeyboardHandoff else {
            guard !keyboardHandoffReloadIsScheduled,
                  let cycleID = keyboardTransitionCycleID
            else { return }
            keyboardHandoffReloadIsScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.keyboardTransitionCycleID == cycleID,
                      self.keyboardTransitionEndsOnFrameChange,
                      self.keyboardHandoffReloadIsScheduled
                else { return }
                // Set the phase first because UIKit may synchronously publish
                // the repopulated frame from inside reloadInputViews().
                self.keyboardHandoffReloadIsScheduled = false
                self.didReloadInputViewsForKeyboardHandoff = true
                UIView.performWithoutAnimation { self.reloadInputViews() }
            }
            return
        }
        finishKeyboardTransitionLayout(handoffOutcome: .settled)
    }

    func finishKeyboardTransitionLayout(
        handoffOutcome: TerminalKeyboardHandoffOutcome = .settled
    ) {
        guard defersLayoutForKeyboardTransition else { return }
        let inheritedTheKeyboard = keyboardTransitionEndsOnFrameChange
        let alreadyReloadedInputViews = didReloadInputViewsForKeyboardHandoff
        let settledHandoffID = activeKeyboardHandoffID
        activeKeyboardHandoffID = nil
        defersLayoutForKeyboardTransition = false
        keyboardTransitionEndsOnFrameChange = false
        didReloadInputViewsForKeyboardHandoff = false
        keyboardHandoffReloadIsScheduled = false
        keyboardTransitionCycleID = nil
        keyboardTransitionFallbackTask?.cancel()
        keyboardTransitionFallbackTask = nil
        if inheritedTheKeyboard, !alreadyReloadedInputViews {
            // Both terminals' accessories were on the keyboard while it
            // changed hands, and that is the frame the keyboard published:
            // one accessory too tall. UIKit does not publish another when the
            // outgoing one leaves, so the layout keeps reserving room for an
            // accessory that is gone. Rebuilding the input views makes it
            // publish the settled frame.
            UIView.performWithoutAnimation { reloadInputViews() }
        }
        setNeedsLayout()
        layoutIfNeeded()
        if hasTerminalGridMetrics {
            // A fresh surface can publish its first grid just before the
            // handoff freeze begins. The bridge correctly rejects that queued
            // pre-freeze callback, and libghostty may suppress an identical
            // post-layout callback. Seed the deferral from the surface
            // delegate's synchronous final metrics so Attach still receives
            // its initial size, without letting the stale grid escape.
            callbackBridge.provideAuthoritativeDeferredSize(
                columns: terminalGridSize.columns,
                rows: terminalGridSize.rows)
        }
        scheduleGridReport(after: Self.gridSettleDelay)
        if inheritedTheKeyboard, let settledHandoffID {
            onKeyboardHandoffEnded?(settledHandoffID, handoffOutcome)
        }
    }

    private func cancelKeyboardTransitionLayoutDeferral() {
        let cancelledHandoffID = activeKeyboardHandoffID
        activeKeyboardHandoffID = nil
        defersLayoutForKeyboardTransition = false
        keyboardTransitionEndsOnFrameChange = false
        didReloadInputViewsForKeyboardHandoff = false
        keyboardHandoffReloadIsScheduled = false
        keyboardTransitionCycleID = nil
        keyboardTransitionFallbackTask?.cancel()
        keyboardTransitionFallbackTask = nil
        keyboardGridReportTask?.cancel()
        keyboardGridReportTask = nil
        callbackBridge.cancelSizeReportDeferral()
        if windowResizeGridIsPending {
            windowResizeGridIsPending = false
            if hasTerminalGridMetrics {
                // The cancelled freeze held the grid a window resize settled
                // on. Without this the Host keeps the pre-resize PTY size
                // until the grid happens to change again.
                callbackBridge.reportSettledSize(
                    columns: terminalGridSize.columns,
                    rows: terminalGridSize.rows)
            }
        }
        if let cancelledHandoffID {
            onKeyboardHandoffEnded?(cancelledHandoffID, .cancelled)
        }
    }

    var usesApplicationCursorKeys: Bool {
        modeTracker.usesApplicationCursorKeys
    }

    var usesBracketedPaste: Bool {
        modeTracker.usesBracketedPaste
    }

    func setTerminalInputView(_ inputView: UIView?) {
        terminalInputView = inputView
    }

    var keyboardActivationRegion: CGRect {
        let caret = caretRect(for: endOfDocument)
        return TerminalKeyboardTapTarget.region(
            caretRect: caret,
            in: bounds,
            minimumHeight: modeTracker.isAlternateScreen
                ? TerminalKeyboardTapTarget.alternateScreenMinimumHeight
                : TerminalKeyboardTapTarget.minimumHeight)
    }

    /// The grid Ghostty last measured this surface against, or `nil` before
    /// the surface has reported one. This is the value a thawing freeze
    /// forwards to the Host as the settled grid.
    var measuredGrid: TerminalGridSize? {
        guard hasTerminalGridMetrics else { return nil }
        return TerminalGridSize(
            columns: terminalGridSize.columns, rows: terminalGridSize.rows)
    }

    /// Where the keyboard-transition grid freeze currently stands.
    var gridReportPhase: TerminalGridReportPhase {
        callbackBridge.gridReportPhase
    }

    /// Observes the freeze's transitions. See ``TerminalGridReportPhase``.
    var onGridReportPhaseChanged: ((
        _ phase: TerminalGridReportPhase, _ forwarded: TerminalGridSize?
    ) -> Void)? {
        get { callbackBridge.onGridReportPhaseChanged }
        set { callbackBridge.onGridReportPhaseChanged = newValue }
    }

    /// Where Ghostty's grid currently sits inside the view, rebuilt from the
    /// metrics of the last resize.
    var gridPointMapper: TerminalGridPointMapper {
        TerminalGridPointMapper(
            viewSize: bounds.size,
            cellSize: terminalCellSize,
            columns: terminalGridSize.columns,
            rows: terminalGridSize.rows,
            scale: window?.screen.nativeScale ?? traitCollection.displayScale)
    }

    /// `point` is where a trackpad or mouse pointer sits; a finger has none,
    /// so its wheel reports aim at the grid's centre.
    @discardableResult
    func scrollTouch(translationY: CGFloat, at point: CGPoint? = nil) -> Int {
        guard canScrollCurrentScreen else { return 0 }
        let rows = touchScrollAccumulator.rows(
            for: translationY,
            pointsPerRow: max(8, terminalCellSize.height))
        guard rows != 0 else { return 0 }
        applyScroll(towardOlderContent: rows > 0, rowCount: abs(rows), at: point)
        onTouchScroll?(rows > 0)
        return rows
    }

    /// One scroll step of `rowCount` lines for chrome that is not a gesture.
    /// Shares ``applyScroll(towardOlderContent:rowCount:)`` with
    /// ``scrollTouch(translationY:)`` and leaves the touch accumulator alone.
    func scrollRows(towardOlderContent: Bool, rows rowCount: Int) {
        guard rowCount > 0 else { return }
        if usesNativeHistoryScroll, isRemoteScrollEnabled,
           let pane = inputController?.liveCmuxPane, pane.currentGrid?.takesWheel == true
        {
            dialogInteraction?.clear()
            historyScrollView.cancelRemoteSync()
            let lines = min(CmuxWheel.maxBatchLines, max(1, (rowCount + 2) / 3))
            let targetRow = historyScrollView.store.preferredRemoteScrollRow
            pane.requestNativeScroll(older: towardOlderContent, lines: lines, viewportRow: targetRow)
            return
        }
        applyScroll(towardOlderContent: towardOlderContent, rowCount: rowCount)
    }

    /// Jumps straight to the live bottom of the terminal: snaps local scrollback
    /// and the native history overlay to bottom, and sends `End` (`\e[F`) to a
    /// remote alternate-screen TUI when local input is enabled.
    private var isJumpingToBottom = false

    func jumpToBottom() {
        dialogInteraction?.clear()
        stopTouchScrollMomentum()
        touchScrollAccumulator.reset()
        isJumpingToBottom = true
        defer { isJumpingToBottom = false }
        historyScrollView.scrollToLiveBottom(animated: false)
        _ = performBindingAction("scroll_to_bottom")
        didPerformBindingAction?("scroll_to_bottom")
        if isLocalInputEnabled, remoteTracksMouse {
            callbackBridge.send(Data("\u{1B}[F".utf8))
        }
    }

    /// Sends a single `PgDn` (`\e[6~`) key sequence to the remote TUI so
    /// scroll-to-bottom loops can advance harnesses (such as `agy`) that ignore `End`.
    func sendPageDown() {
        guard isLocalInputEnabled else { return }
        stopTouchScrollMomentum()
        historyScrollView.stopMomentumIfRunning()
        historyScrollView.cancelRemoteSync()
        callbackBridge.send(Data("\u{1B}[6~".utf8))
    }

    /// Test seam observing local Ghostty binding actions from scroll paths.
    var didPerformBindingAction: ((String) -> Void)?

    /// Remote wheel / cursor sequence when the mode tracker supplies one;
    /// otherwise local `scroll_page_lines`. Shared by touch and the jump
    /// control so they cannot drift. `refs #268`.
    private func applyScroll(towardOlderContent: Bool, rowCount: Int, at point: CGPoint? = nil) {
        dialogInteraction?.clear()
        if let sequence = modeTracker.remoteScrollSequence(
            towardOlderContent: towardOlderContent,
            columns: terminalGridSize.columns,
            rows: terminalGridSize.rows,
            at: point.flatMap { gridPointMapper.cell(at: $0) })
        {
            guard isRemoteScrollEnabled else { return }
            callbackBridge.scroll(sequence, rows: rowCount)
        } else {
            let localRows = towardOlderContent ? -rowCount : rowCount
            let action = "scroll_page_lines:\(localRows)"
            _ = performBindingAction(action)
            didPerformBindingAction?(action)
        }
    }

    private func installTouchScrolling() {
        let directTouch = NSNumber(value: UITouch.TouchType.direct.rawValue)
        for case let pan as UIPanGestureRecognizer in gestureRecognizers ?? [] {
            if !pan.allowedScrollTypesMask.isEmpty {
                pan.isEnabled = false
            } else if pan.allowedTouchTypes.contains(directTouch) {
                // Keep native selection extension and two-finger scrollback.
                // The delegate admits ordinary one-finger scrolling only to
                // Heeler, which preserves semantic remote TUI wheel input.
                inlineSelectionPan = pan
                touchScrollGesture.require(toFail: pan)
            }
        }
        inlineSelectionTap = gestureRecognizers?
            .compactMap { $0 as? UITapGestureRecognizer }
            .first { $0.numberOfTapsRequired == 1 && $0.allowedTouchTypes.contains(directTouch) }

        for case let tap as UITapGestureRecognizer in gestureRecognizers ?? []
            where tap.numberOfTapsRequired > 1 && tap.allowedTouchTypes.contains(directTouch)
        {
            linkTapGesture.require(toFail: tap)
        }
        linkTapGesture.allowedTouchTypes = [directTouch]
        linkTapGesture.delegate = self
        addGestureRecognizer(linkTapGesture)
        inlineSelectionTap?.require(toFail: linkTapGesture)

        touchScrollGesture.allowedTouchTypes = [directTouch]
        touchScrollGesture.maximumNumberOfTouches = 1
        touchScrollGesture.cancelsTouchesInView = false
        touchScrollGesture.delegate = self
        addGestureRecognizer(touchScrollGesture)

        installNativeHistoryScroll(directTouch: directTouch)

        pointerScrollGesture.delegate = self
        addGestureRecognizer(pointerScrollGesture)
    }

    /// Ghostty ships its own pinch handler that mutates the surface font size
    /// behind the app's back. Zoom has to be app state to persist, so that
    /// gesture steps aside for one that routes through `onFontSizeChanged`.
    private func installZoom() {
        for case let pinch as UIPinchGestureRecognizer in gestureRecognizers ?? [] {
            pinch.isEnabled = false
        }
        addGestureRecognizer(zoomGesture)
    }

    @objc private func handleHerdrZoomGesture(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            zoomBaseFontSize = appliedFontSize
        case .changed:
            guard let zoomBaseFontSize else { return }
            zoom(to: zoomBaseFontSize * Float(gesture.scale))
        case .ended, .cancelled, .failed:
            zoomBaseFontSize = nil
        default:
            break
        }
    }

    /// ⌘+ / ⌘- would otherwise reach Ghostty's own font-size keybinds, which
    /// leaves the global setting stale. Handle them here and swallow both the
    /// press and its release so Ghostty never sees the shortcut.
    ///
    /// Every other ⌘ chord goes up the responder chain instead of to Ghostty,
    /// whose `pressesBegan` never calls super: a text-input first responder
    /// gets key presses before the scene's key commands, so a swallowed chord
    /// would leave every app shortcut dead while the terminal is focused.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        dialogInteraction?.clear()
        let incoming = Set(presses.map(ObjectIdentifier.init))
        if let token = echoSuppression?.pressToken, !incoming.contains(token) {
            echoSuppression = nil
        }
        var forwarded: Set<UIPress> = []
        var sceneCommands: Set<UIPress> = []
        for press in presses {
            if press.key.map({ Self.hardwarePressRoute(for: $0) }) == .sceneCommand {
                pressesRoutedToSceneCommands.insert(ObjectIdentifier(press))
                sceneCommands.insert(press)
                continue
            }
            guard let step = Self.zoomShortcutStep(for: press) else {
                if let key = press.key,
                    let physical = Self.physicalKey(
                        keyCode: key.keyCode,
                        characters: key.characters,
                        charactersIgnoringModifiers: key.charactersIgnoringModifiers,
                        modifierFlags: key.modifierFlags),
                    beginPhysicalKeyForArmedModifiers(
                        physical, token: ObjectIdentifier(press))
                {
                    pressesConsumedByArmedModifiers.insert(ObjectIdentifier(press))
                    continue
                }
                forwarded.insert(press)
                continue
            }
            zoom(to: appliedFontSize + step)
        }
        if !sceneCommands.isEmpty {
            next?.pressesBegan(sceneCommands, with: event)
        }
        guard !forwarded.isEmpty else { return }
        for press in forwarded where press.key?.keyCode == .keyboardDeleteOrBackspace
            && press.key?.modifierFlags.isDisjoint(with: [.command, .control, .alternate]) == true
        {
            deleteBackwardFromTextInputForHardwareKey()
        }
        super.pressesBegan(forwarded, with: event)
    }

    /// A hardware Backspace reaches the PTY through Ghostty's key path, not
    /// `deleteBackward`, so the document would keep the deleted character —
    /// and the Korean keyboard, which rebuilds syllables from that document,
    /// would bring it back on the next keystroke ("지원" ⌫ "안" → "원안").
    private func deleteBackwardFromTextInputForHardwareKey() {
        guard markedTextRange == nil, let range = textInputDeletionRange() else { return }
        koreanResyllabification.reset()
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        deleteFromTextInputStorage(in: range)
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let sceneCommands = presses.filter { forgetSceneCommandPress($0) }
        if !sceneCommands.isEmpty {
            next?.pressesEnded(sceneCommands, with: event)
        }
        let forwarded = presses.subtracting(sceneCommands).filter { press in
            let consumed = forgetConsumedArmedModifierPress(press)
            endPhysicalKeyForArmedModifiers(token: ObjectIdentifier(press))
            return Self.zoomShortcutStep(for: press) == nil && !consumed
        }
        guard !forwarded.isEmpty else { return }
        super.pressesEnded(Set(forwarded), with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // Filter only presses this feature consumed. Zoom ⌘+/⌘− cancellations
        // must reach the superclass exactly as they did before this override.
        let sceneCommands = presses.filter { forgetSceneCommandPress($0) }
        if !sceneCommands.isEmpty {
            next?.pressesCancelled(sceneCommands, with: event)
        }
        var forwarded: Set<UIPress> = []
        for press in presses.subtracting(sceneCommands) {
            let consumed = forgetConsumedArmedModifierPress(press)
            cancelPhysicalKeyForArmedModifiers(token: ObjectIdentifier(press))
            if !consumed {
                forwarded.insert(press)
            }
        }
        guard !forwarded.isEmpty else { return }
        super.pressesCancelled(Set(forwarded), with: event)
    }

    /// Applies a one-shot ⌃/⌥/⇧, unioned with modifiers the physical key
    /// already held. Returns false when nothing is armed, or when encoding
    /// the key fails, so Ghostty still receives the original event. A failed
    /// send leaves the armed set in place for a later key the encoder can
    /// represent.
    @discardableResult
    func applyArmedModifiers(
        to key: AgentQuickKey,
        physicalModifiers: TerminalKeyModifiers = []
    ) -> Bool {
        guard let keyboardControl, !keyboardControl.pendingModifiers.isEmpty else {
            return false
        }
        return keyboardControl.sendQuickKey(key, combining: physicalModifiers)
    }

    /// The only consume path `pressesBegan` uses. Tests drive the same seam
    /// with `(key identity, physical modifier flags)` because `UIPress` cannot
    /// be constructed in the suite.
    @discardableResult
    func beginPhysicalKeyForArmedModifiers(
        _ key: ArmedModifierPhysicalKey,
        token: ObjectIdentifier
    ) -> Bool {
        guard applyArmedModifiers(to: key.key, physicalModifiers: key.physicalModifiers) else {
            return false
        }
        switch key.key {
        case .character(let character):
            echoSuppression = ArmedModifierEchoSuppression(
                pressToken: token, expectedInsert: character, expectBackspace: false)
        case .backspace:
            echoSuppression = ArmedModifierEchoSuppression(
                pressToken: token, expectedInsert: nil, expectBackspace: true)
        default:
            echoSuppression = ArmedModifierEchoSuppression(
                pressToken: token, expectedInsert: nil, expectBackspace: false)
        }
        return true
    }

    func endPhysicalKeyForArmedModifiers(token: ObjectIdentifier) {
        clearEchoSuppression(for: token)
    }

    func cancelPhysicalKeyForArmedModifiers(token: ObjectIdentifier) {
        clearEchoSuppression(for: token)
    }

    /// Maps a hardware `UIKey` to the press seam. ⌘ chords return nil so they
    /// are never intercepted. Printable identity prefers `characters` so
    /// Shift+c stays `"C"`. Characters the Ghostty US-key encoder cannot
    /// represent also return nil; `applyArmedModifiers` still refuses a
    /// failed send so an unmapped or unencodable press is forwarded.
    static func physicalKey(
        keyCode: UIKeyboardHIDUsage,
        characters: String,
        charactersIgnoringModifiers: String,
        modifierFlags: UIKeyModifierFlags
    ) -> ArmedModifierPhysicalKey? {
        guard !modifierFlags.contains(.command),
            let identity = quickKey(
                keyCode: keyCode,
                characters: characters,
                charactersIgnoringModifiers: charactersIgnoringModifiers)
        else { return nil }
        return ArmedModifierPhysicalKey(
            key: identity,
            physicalModifiers: physicalModifiers(from: modifierFlags))
    }

    private func applyArmedModifiers(toInsertedText text: String) -> Bool {
        if text == "\n" || text == "\r" {
            return applyArmedModifiers(to: .enter)
        }
        guard text.count == 1, let character = text.first else { return false }
        return applyArmedModifiers(to: .character(character))
    }

    private func consumeMatchingInsertEcho(_ text: String) -> Bool {
        guard let suppression = echoSuppression else { return false }
        if text.count == 1, text.first == suppression.expectedInsert {
            echoSuppression = nil
            return true
        }
        echoSuppression = nil
        return false
    }

    private func consumeMatchingBackspaceEcho() -> Bool {
        guard let suppression = echoSuppression else { return false }
        if suppression.expectBackspace {
            echoSuppression = nil
            return true
        }
        echoSuppression = nil
        return false
    }

    private func clearEchoSuppression(for pressToken: ObjectIdentifier) {
        if echoSuppression?.pressToken == pressToken {
            echoSuppression = nil
        }
    }

    private func forgetSceneCommandPress(_ press: UIPress) -> Bool {
        pressesRoutedToSceneCommands.remove(ObjectIdentifier(press)) != nil
    }

    private func forgetConsumedArmedModifierPress(_ press: UIPress) -> Bool {
        pressesConsumedByArmedModifiers.remove(ObjectIdentifier(press)) != nil
    }

    private static func physicalModifiers(
        from flags: UIKeyModifierFlags
    ) -> TerminalKeyModifiers {
        var modifiers = TerminalKeyModifiers()
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.alternate) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return modifiers
    }

    private static func printableCharacter(_ string: String) -> Character? {
        guard string.count == 1, let character = string.first,
            !character.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .control
            })
        else {
            return nil
        }
        return character
    }

    private static func quickKey(
        keyCode: UIKeyboardHIDUsage,
        characters: String,
        charactersIgnoringModifiers: String
    ) -> AgentQuickKey? {
        switch keyCode {
        case .keyboardEscape: return .escape
        case .keyboardTab: return .tab
        case .keyboardReturnOrEnter: return .enter
        case .keyboardDeleteOrBackspace: return .backspace
        case .keyboardDeleteForward: return .forwardDelete
        case .keyboardLeftArrow: return .left
        case .keyboardRightArrow: return .right
        case .keyboardUpArrow: return .up
        case .keyboardDownArrow: return .down
        case .keyboardHome: return .home
        case .keyboardEnd: return .end
        case .keyboardPageUp: return .pageUp
        case .keyboardPageDown: return .pageDown
        case .keyboardInsert: return .insert
        case .keyboardF1: return .function(.f1)
        case .keyboardF2: return .function(.f2)
        case .keyboardF3: return .function(.f3)
        case .keyboardF4: return .function(.f4)
        case .keyboardF5: return .function(.f5)
        case .keyboardF6: return .function(.f6)
        case .keyboardF7: return .function(.f7)
        case .keyboardF8: return .function(.f8)
        case .keyboardF9: return .function(.f9)
        case .keyboardF10: return .function(.f10)
        case .keyboardF11: return .function(.f11)
        case .keyboardF12: return .function(.f12)
        default:
            if let character = printableCharacter(characters)
                ?? printableCharacter(charactersIgnoringModifiers),
                TerminalKeyPress(typing: character) != nil
            {
                return .character(character)
            }
            return nil
        }
    }

    private static func zoomShortcutStep(for press: UIPress) -> Float? {
        guard let key = press.key,
            case .zoom(let step) = hardwarePressRoute(for: key)
        else { return nil }
        return step
    }

    private static func hardwarePressRoute(for key: UIKey) -> HardwarePressRoute {
        hardwarePressRoute(
            charactersIgnoringModifiers: key.charactersIgnoringModifiers,
            modifierFlags: key.modifierFlags)
    }

    /// Where a hardware press goes. ⌘+ / ⌘− step the zoom here, any other ⌘
    /// chord belongs to the scene's key commands, and everything else,
    /// including Ctrl, Esc, and arrows, reaches Ghostty unchanged.
    static func hardwarePressRoute(
        charactersIgnoringModifiers: String,
        modifierFlags: UIKeyModifierFlags
    ) -> HardwarePressRoute {
        guard modifierFlags.contains(.command) else { return .terminal }
        switch charactersIgnoringModifiers {
        case "+", "=": return .zoom(1)
        case "-", "_": return .zoom(-1)
        default: return .sceneCommand
        }
    }

    override func toggleSoftwareKeyboard() {
        // Ghostty calls this only for a single tap after selection/menu handling.
        // cmux drops Ghostty's raw mouse reports and receives this one semantic click.
        guard let tap = inlineSelectionTap, tap.state == .ended else { return }
        let point = tap.location(in: self)
        defer { touchedCell = nil; touchedPane = nil; touchedHistory = false }
        if let pane = inputController?.liveCmuxPane, touchedPane === pane, pane.tracksMouse {
            if touchedHistory || !atLiveEdge {
                historyScrollView.scrollToLiveBottom(animated: true)
                _ = performBindingAction("scroll_to_bottom")
                return
            }
            if let touchedCell, let current = mouseCell(at: point, in: pane), current.sameCell(as: touchedCell) {
                if clickOrHold(current, at: point) { return }
            }
            if tapAction(at: point) == .report(raisesKeyboard: true), !isLocalInputEnabled {
                dialogInteraction?.source?.focusInput()
                return
            }
        }
        // A program that reads the mouse takes the tap as a click; the keyboard then comes from its
        // button or a hardware key. cmux took its own branch above.
        if inputController?.sendsTapClicks == true, inputController?.liveCmuxPane == nil, isLocalInputEnabled,
            case .report = tapAction(at: point),
            let cell = gridPointMapper.cell(at: point),
            let click = modeTracker.clickSequence(column: cell.column, row: cell.row)
        {
            dialogInteraction?.clear()
            callbackBridge.onSend?(click)
            return
        }
        if isLocalInputEnabled, tapAction(at: point) == .report(raisesKeyboard: true) { requestKeyboard() }
    }

    /// What a tap means, given what the terminal is currently doing.
    ///
    /// In the normal buffer the keyboard follows the input row alone, so that a
    /// touch meant for native scrollback is never answered with a keyboard-driven
    /// viewport resize.
    ///
    /// The alternate screen reaches further, two ways. The caret band grows to
    /// three rows' worth, because an agent TUI parks its caret below the row
    /// the user reads as the prompt (Claude Code's visible `>` measured
    /// 16–40 pt above it, #90). And the bottom quarter always answers, because
    /// chat-style TUIs (Claude Code, Codex, Amp, Droid, …) pin their input box
    /// there while parking the caret in tool-specific spots the band cannot
    /// chase. Whole-screen activation was tried first (#92) and answered every
    /// output-area tap with the keyboard.
    func tapAction(at location: CGPoint) -> TerminalTapAction {
        if isTouchScrollMomentumRunning || historyScrollView.isDecelerating { return .haltMomentum }
        if keyboardActivationRegion.contains(location) {
            return .report(raisesKeyboard: true)
        }
        let inBottomBand = modeTracker.isAlternateScreen
            && TerminalKeyboardTapTarget.alternateScreenBottomRegion(in: bounds)
                .contains(location)
        return .report(raisesKeyboard: inBottomBand)
    }

    var isTouchScrollMomentumRunning: Bool {
        touchScrollMomentumDisplayLink != nil
    }

    @objc private func handleHerdrTouchScrollGesture(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            stopTouchScrollMomentum()
            touchScrollAccumulator.reset()
            onScrollDragBegan?()
        case .changed:
            let space = superview ?? self
            _ = scrollTouch(translationY: gesture.translation(in: space).y)
            gesture.setTranslation(.zero, in: space)
        case .ended:
            startTouchScrollMomentum(velocityY: gesture.velocity(in: self).y)
        case .cancelled, .failed:
            stopTouchScrollMomentum()
            touchScrollAccumulator.reset()
            onScrollDragBegan?()
        default:
            break
        }
    }

    /// Trackpad and mouse-wheel scrolling take the touch path to the remote
    /// application. Like Ghostty's own wheel handler, this adds no momentum;
    /// a scroll only halts a running flick. The row remainder carries across
    /// gestures because a wheel notch can be shorter than a row. Wheel reports
    /// aim at the pointer's cell, so a split TUI (tmux, vim) scrolls the pane
    /// under it. A scroll pan's location moves with its translation as though
    /// a finger dragged, already by the recognition threshold at `.began`, so
    /// the pointer sits at the location less the translation.
    @objc private func handleHerdrPointerScrollGesture(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed, .ended:
            if gesture.state == .began {
                stopTouchScrollMomentum()
                onScrollDragBegan?()
                let location = gesture.location(in: self)
                let translation = gesture.translation(in: self)
                pointerScrollLocation = CGPoint(
                    x: location.x - translation.x,
                    y: location.y - translation.y)
            }
            let space = superview ?? self
            _ = scrollTouch(
                translationY: gesture.translation(in: space).y,
                at: pointerScrollLocation ?? gesture.location(in: self))
            gesture.setTranslation(.zero, in: space)
            if gesture.state == .ended {
                pointerScrollLocation = nil
            }
        default:
            pointerScrollLocation = nil
        }
    }

    func startTouchScrollMomentum(velocityY: CGFloat) {
        guard canScrollCurrentScreen else {
            stopTouchScrollMomentum()
            touchScrollAccumulator.reset()
            return
        }
        guard let momentum = TerminalTouchMomentum(velocity: velocityY) else {
            touchScrollAccumulator.reset()
            return
        }
        stopTouchScrollMomentum()
        touchScrollMomentum = momentum
        touchScrollMomentumTimestamp = 0
        let displayLink = CADisplayLink(
            target: TouchScrollMomentumTicker(self),
            selector: #selector(TouchScrollMomentumTicker.tick(_:)))
        touchScrollMomentumDisplayLink = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    fileprivate func advanceTouchScrollMomentum(_ displayLink: CADisplayLink) {
        guard canScrollCurrentScreen, touchScrollMomentum != nil else {
            stopTouchScrollMomentum()
            touchScrollAccumulator.reset()
            return
        }
        guard touchScrollMomentumTimestamp > 0 else {
            touchScrollMomentumTimestamp = displayLink.timestamp
            return
        }

        let elapsed = displayLink.timestamp - touchScrollMomentumTimestamp
        touchScrollMomentumTimestamp = displayLink.timestamp
        guard let points = touchScrollMomentum?.advance(elapsed: elapsed) else {
            stopTouchScrollMomentum()
            touchScrollAccumulator.reset()
            return
        }
        _ = scrollTouch(translationY: points)
    }

    private func stopTouchScrollMomentum() {
        touchScrollMomentumDisplayLink?.invalidate()
        touchScrollMomentumDisplayLink = nil
        touchScrollMomentum = nil
        touchScrollMomentumTimestamp = 0
    }

    // MARK: Native History Scroll (UIScrollView over TerminalRowStore)

    private var usesNativeHistoryScroll: Bool {
        TerminalNativeScroll.isEnabled() && canScrollCurrentScreen
            && inputController?.liveCmuxPane != nil && historyScrollView.hasContent
    }

    private func installNativeHistoryScroll(directTouch: NSNumber) {
        historyScrollView.frame = bounds
        historyScrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        historyScrollView.onDragBegan = { [weak self] in
            guard let self else { return }
            self.dialogInteraction?.clear()
            self.stopTouchScrollMomentum()
            self.touchScrollAccumulator.reset()
            self.onScrollDragBegan?()
            self.inputController?.liveCmuxPane?.beginNativeScrollDrag()
        }
        historyScrollView.onWillFlushPendingGrid = { [weak self] in
            self?.syncHistoryScrollMetrics()
        }
        historyScrollView.onWillShowOverlay = { [weak self] in
            self?.syncHistoryScrollMetrics()
        }
        historyScrollView.onRequestRemoteScroll = { [weak self] older, lines in
            guard let self, self.isRemoteScrollEnabled else { return }
            let targetRow = self.historyScrollView.store.preferredRemoteScrollRow
            self.inputController?.liveCmuxPane?.requestNativeScroll(
                older: older, lines: lines, viewportRow: targetRow)
            if !self.isJumpingToBottom {
                self.onTouchScroll?(older)
            }
        }
        historyScrollView.onCoverageChanged = { [weak self] in
            self?.syncGhosttyVisibility()
            self?.updateHistoryFindButtonVisibility()
        }
        historyScrollView.onSelectionChanged = { [weak self] active in
            if !active {
                self?.historyEditMenuInteraction.dismissMenu()
            }
        }
        historyScrollView.onSelectionMenuRequested = { [weak self] rect in
            guard let self, self.historyScrollView.hasSelection else { return }
            let targetRect = self.historyScrollView.convert(rect, to: self)
            let config = UIEditMenuConfiguration(
                identifier: "terminal.history.selection",
                sourcePoint: CGPoint(x: targetRect.midX, y: targetRect.minY))
            self.historyEditMenuInteraction.presentEditMenu(with: config)
        }
        historyScrollView.onFindStateChanged = { [weak self] currentIndex, totalCount in
            guard let self else { return }
            self.historyFindBar?.updateCount(
                currentIndex: currentIndex,
                totalCount: totalCount,
                hasQuery: !self.historyScrollView.findQuery.isEmpty)
        }
        addSubview(historyScrollView)
        addInteraction(historyEditMenuInteraction)
        installHistoryFindButton()

        let selectLongPress = historyScrollView.selectionLongPressGesture
        selectLongPress.allowedTouchTypes = [directTouch]
        selectLongPress.addTarget(self, action: #selector(handleHistorySelectionLongPress(_:)))
        addGestureRecognizer(selectLongPress)

        let pan = historyScrollView.panGestureRecognizer
        pan.allowedTouchTypes = [directTouch]
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        historyScrollView.scrollView.shouldBeginPan = { [weak self] gesture in
            guard let self, self.usesNativeHistoryScroll, !self.hasInlineSelection,
                  !self.historyScrollView.hasSelection else { return false }
            // When UIScrollView is decelerating, UIKit invokes gestureRecognizerShouldBegin
            // immediately on touch-down (with velocity == .zero) to catch the glide and let
            // the same touch turn straight into a new drag/flick.
            if self.historyScrollView.isDecelerating {
                self.dialogInteraction?.clear()
                return true
            }
            let velocity = gesture.velocity(in: self)
            let verticalDirection: CGFloat
            if velocity == .zero {
                let translation = gesture.translation(in: self)
                guard abs(translation.y) > abs(translation.x) else { return false }
                verticalDirection = translation.y
            } else {
                guard abs(velocity.y) > abs(velocity.x) else { return false }
                verticalDirection = velocity.y
            }
            // When already resting at the live bottom with nothing below, ignore
            // swipes trying to scroll further down (finger moving up, dy < 0) so
            // we never flash the overlay, rubber-band blank space, or jerk.
            if verticalDirection < 0, self.historyScrollView.isAtLiveBottomWithNothingBelowForPan() {
                return false
            }
            self.dialogInteraction?.clear()
            return true
        }
        if let inlineSelectionPan {
            pan.require(toFail: inlineSelectionPan)
        }
        addGestureRecognizer(pan)
    }

    private func bindCmuxPaneForNativeScroll() {
        let pane = inputController?.liveCmuxPane
        guard pane !== observedCmuxPane else { return }
        observedCmuxPane?.onGridReceived = nil
        observedCmuxPane?.onFullRepaint = nil
        observedCmuxPane = pane
        historyScrollView.isDirectMode = (pane != nil)
        historyScrollView.reset()
        hideCmuxSizeBadge()
        guard let pane else { return }
        syncHistoryScrollMetrics()
        if let existing = pane.currentGrid {
            historyScrollView.ingestLive(existing)
            historyScrollView.scrollToLiveBottom(animated: false)
            updateCmuxSizeBadge(server: (existing.columns, existing.rows))
        }
        pane.onGridReceived = { [weak self] grid in
            self?.ingestCmuxGridForNativeScroll(grid)
        }
        pane.onFullRepaint = { [weak self] in
            guard let self, !self.historyScrollView.isViewingHistory else { return }
            self.historyScrollView.scrollToLiveBottom(animated: false)
            if !self.historyScrollView.isDirectMode {
                _ = self.performBindingAction("scroll_to_bottom")
                self.didPerformBindingAction?("scroll_to_bottom")
            }
        }
    }

    private func ingestCmuxGridForNativeScroll(_ grid: CmuxGrid) {
        if historyScrollView.isDirectMode || !historyScrollView.isHidden {
            syncHistoryScrollMetrics()
        }
        historyScrollView.ingestLive(grid)
        updateCmuxSizeBadge(server: (grid.columns, grid.rows))
    }

    private func layoutCmuxSizeBadge() {
        if cmuxSizeBadge.superview == nil {
            var config = UIButton.Configuration.filled()
            config.cornerStyle = .capsule
            config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.68)
            config.baseForegroundColor = UIColor.white.withAlphaComponent(0.9)
            config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 9, bottom: 4, trailing: 9)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
                return out
            }
            cmuxSizeBadge.configuration = config
            cmuxSizeBadge.isHidden = true
            cmuxSizeBadge.addTarget(self, action: #selector(cmuxSizeBadgeTapped), for: .touchUpInside)
            addSubview(cmuxSizeBadge)
        }
        let size = cmuxSizeBadge.intrinsicContentSize
        let x = max(8, bounds.width - size.width - 10)
        let y: CGFloat = 6
        cmuxSizeBadge.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        bringSubviewToFront(cmuxSizeBadge)
    }

    private func updateCmuxSizeBadge(server: (columns: Int, rows: Int)) {
        lastCmuxServerSize = server
        guard historyScrollView.isDirectMode, hasTerminalGridMetrics else {
            hideCmuxSizeBadge()
            return
        }
        let local = terminalGridSize
        if server.columns == local.columns && server.rows == local.rows {
            hideCmuxSizeBadge()
            return
        }
        let pair = CmuxSizeBadgePair(
            serverColumns: server.columns,
            serverRows: server.rows,
            localColumns: local.columns,
            localRows: local.rows)
        if lastCmuxSizeBadgePair == pair, (!cmuxSizeBadge.isHidden || cmuxSizeBadgeTask != nil) {
            return
        }
        lastCmuxSizeBadgePair = pair
        let title = "\(server.columns)×\(server.rows) → \(local.columns)×\(local.rows) ↻"
        if !cmuxSizeBadge.isHidden {
            cmuxSizeBadge.configuration?.title = title
            layoutCmuxSizeBadge()
            return
        }
        cmuxSizeBadgeTask?.cancel()
        cmuxSizeBadgeTask = Task { @MainActor [weak self] in
            guard (try? await Task.sleep(for: .milliseconds(1500))) != nil, let self else { return }
            self.cmuxSizeBadgeTask = nil
            guard self.historyScrollView.isDirectMode,
                  self.hasTerminalGridMetrics,
                  let currentServer = self.lastCmuxServerSize
            else { return }
            let currentLocal = self.terminalGridSize
            guard currentServer.columns != currentLocal.columns || currentServer.rows != currentLocal.rows else { return }
            self.lastCmuxSizeBadgePair = CmuxSizeBadgePair(
                serverColumns: currentServer.columns,
                serverRows: currentServer.rows,
                localColumns: currentLocal.columns,
                localRows: currentLocal.rows)
            self.cmuxSizeBadge.configuration?.title = "\(currentServer.columns)×\(currentServer.rows) → \(currentLocal.columns)×\(currentLocal.rows) ↻"
            self.cmuxSizeBadge.isHidden = false
            self.layoutCmuxSizeBadge()
        }
    }

    private func hideCmuxSizeBadge() {
        cmuxSizeBadgeTask?.cancel()
        cmuxSizeBadgeTask = nil
        cmuxSizeBadge.isHidden = true
    }

    @objc private func cmuxSizeBadgeTapped() {
        observedCmuxPane?.forceResyncSize(reason: "tap")
        hideCmuxSizeBadge()
    }

    private func syncHistoryScrollMetrics() {
        let mapper = gridPointMapper
        historyScrollView.updateMetrics(
            gridOrigin: mapper.gridOrigin,
            cellSize: mapper.cellSize,
            columns: terminalGridSize.columns,
            rows: terminalGridSize.rows,
            fontSize: fittedFontSize ?? appliedFontSize,
            fontFamily: appliedFontFamily,
            theme: appliedTheme)
    }

    /// Stops Ghostty's display link while nobody can see what it draws. The
    /// surface keeps its grid and still answers size changes.
    private func syncGhosttyVisibility() {
        let visible = !isPausedOffscreen && !historyScrollView.coversTerminal
        guard visible != isGhosttyVisible else { return }
        isGhosttyVisible = visible
        setSurfaceVisible(visible)
    }

    /// Undoes ``pauseOffscreenResources()`` for a kept surface that a screen
    /// shows again. The next SwiftUI update binds its cmux pane again.
    func resumeOnscreenResources() {
        isPausedOffscreen = false
        syncGhosttyVisibility()
    }

    /// Drops transient tile bitmaps, display links, and pending tasks when
    /// a retained surface moves offscreen.
    func pauseOffscreenResources() {
        isPausedOffscreen = true
        syncGhosttyVisibility()
        observedCmuxPane?.onGridReceived = nil
        observedCmuxPane?.onFullRepaint = nil
        observedCmuxPane = nil
        historyScrollView.isDirectMode = false
        historyScrollView.reset()
        hideCmuxSizeBadge()
        lastCmuxServerSize = nil
        stopTouchScrollMomentum()
        touchScrollAccumulator.reset()
        viewportSnapshotTask?.cancel()
        viewportSnapshotTask = nil
        viewportSnapshotDeadline = nil
        hasPendingViewportSnapshot = false
        fitRecheck?.cancel()
        fitRecheck = nil
        rateLimitRetry?.cancel()
        rateLimitRetry = nil
        isAwaitingFitMetrics = false
        surfaceScaleSettleTask?.cancel()
        surfaceScaleSettleTask = nil
        keyboardGridReportTask?.cancel()
        keyboardGridReportTask = nil
        if windowResizeGridIsPending || callbackBridge.gridReportPhase != .live {
            windowResizeGridIsPending = false
            callbackBridge.cancelSizeReportDeferral()
            callbackBridge.clearDeliveredGridSize()
        }
        forgetTypedLine()
    }

    /// Releases view-layer backing and detaches from any superview before the
    /// retained `HeelerTerminalView` reference is dropped.
    func releaseOffscreenSurfaceBacking() {
        pauseOffscreenResources()
        terminalInputView = nil
        removeOrphanedSurfaceLayers()
        removeFromSuperview()
    }

    func captureBoundedViewportFallbackText(maxUTF8Bytes: Int = 8_192) -> String? {
        guard let raw = readCurrentViewportText(), !raw.isEmpty else { return nil }
        let trimmed = raw.replacingOccurrences(of: "\n+$", with: "", options: .regularExpression)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count > maxUTF8Bytes else { return trimmed }
        var index = trimmed.utf8.index(trimmed.utf8.endIndex, offsetBy: -maxUTF8Bytes)
        while index < trimmed.endIndex, index.samePosition(in: trimmed.unicodeScalars) == nil {
            index = trimmed.utf8.index(after: index)
        }
        let tail = String(trimmed[index...])
        if let newline = tail.firstIndex(of: "\n") {
            return String(tail[tail.index(after: newline)...])
        }
        return tail
    }

    func seedFallbackViewportText(_ text: String) {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        guard !normalized.isEmpty else { return }
        terminalSession.receive(Data(normalized.utf8))
    }

    private func reliableInputDidBegin() {
        dialogInteraction?.clear()
        historyScrollView.scrollToLiveBottom(animated: false)
        stopTouchScrollMomentum()
        touchScrollAccumulator.reset()
    }

    /// Stops inertial remote scroll. App-owned Esc no longer goes through
    /// Ghostty `sendInput`, so it calls this instead of relying on that hook.
    func noteReliableInputBegan() {
        reliableInputDidBegin()
        forgetTypedLine()
    }
}

extension HeelerTerminalView: TerminalSurfaceOpenURLDelegate,
    TerminalSurfaceLifecycleDelegate, TerminalSurfaceGridResizeDelegate, TerminalSurfaceScrollbarDelegate
{
    func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        if dialogScrollbar != scrollbar { touchedCell = nil }
        dialogScrollbar = scrollbar
        dialogInteraction?.scrollbarChanged(scrollbar)
    }

    private func viewportLinesAndCell(
        at point: CGPoint
    ) -> (lines: [String], row: Int, column: Int, gridColumns: Int)? {
        if !historyScrollView.isHidden {
            return historyScrollView.visibleLinesAndCell(
                at: convert(point, to: historyScrollView))
        }
        guard hasTerminalGridMetrics else { return nil }
        let mapper = gridPointMapper
        let gridFrame = CGRect(
            origin: mapper.gridOrigin,
            size: CGSize(
                width: CGFloat(mapper.columns) * mapper.cellSize.width,
                height: CGFloat(mapper.rows) * mapper.cellSize.height))
        guard gridFrame.contains(point),
              let cell = mapper.cell(at: point),
              let text = terminalSession.readViewportText()
        else {
            return nil
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0.last == "\r" ? $0.dropLast() : $0[...])
        }
        return (lines, cell.row - 1, cell.column - 1, mapper.columns)
    }

    func webURL(at point: CGPoint) -> URL? {
        guard let hit = viewportLinesAndCell(at: point) else { return nil }
        return TerminalLinkPolicy.url(
            inViewportLines: hit.lines,
            atRow: hit.row,
            column: hit.column,
            gridColumns: hit.gridColumns)
    }

    func hostMediaPath(at point: CGPoint) -> String? {
        guard let hit = viewportLinesAndCell(at: point) else { return nil }
        return TerminalLinkPolicy.mediaPath(
            inViewportLines: hit.lines,
            atRow: hit.row,
            column: hit.column,
            gridColumns: hit.gridColumns)
    }

    @objc private func handleHistorySelectionLongPress(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: historyScrollView)
        switch gesture.state {
        case .began:
            _ = historyScrollView.beginSelection(at: point)
        case .changed:
            historyScrollView.updateSelection(at: point)
        case .ended:
            historyScrollView.endSelection()
        case .cancelled, .failed:
            historyScrollView.clearSelection()
        default:
            break
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        guard historyScrollView.hasContent else { return super.keyCommands }
        let findCommand = UIKeyCommand(
            title: String(localized: "Find in Scrollback"),
            action: #selector(showHistoryFind),
            input: "f",
            modifierFlags: .command)
        return (super.keyCommands ?? []) + [findCommand]
    }

    private func installHistoryFindButton() {
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        config.baseBackgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.86)
        config.baseForegroundColor = UIColor.label
        config.image = UIImage(
            systemName: "magnifyingglass",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        historyFindButton.configuration = config
        historyFindButton.layer.borderWidth = 0.5
        historyFindButton.layer.borderColor = UIColor.separator.cgColor
        historyFindButton.layer.cornerRadius = 17
        historyFindButton.clipsToBounds = true
        historyFindButton.accessibilityLabel = String(localized: "Find in Scrollback")
        historyFindButton.accessibilityIdentifier = "terminal.history.find.button"
        historyFindButton.isHidden = true
        historyFindButton.addTarget(self, action: #selector(showHistoryFind), for: .touchUpInside)
        addSubview(historyFindButton)
    }

    private func layoutHistoryFindButton() {
        guard historyFindButton.superview != nil else { return }
        let size: CGFloat = 34
        let topInset = max(6, safeAreaInsets.top + 6)
        let y = cmuxSizeBadge.isHidden ? topInset : max(topInset, cmuxSizeBadge.frame.maxY + 6)
        let x = max(8, bounds.width - size - 8)
        historyFindButton.frame = CGRect(x: x, y: y, width: size, height: size)
        bringSubviewToFront(historyFindButton)
    }

    private func updateHistoryFindButtonVisibility() {
        let shouldShow = !historyScrollView.isHidden && historyFindBar == nil
        historyFindButton.isHidden = !shouldShow
        if shouldShow {
            layoutHistoryFindButton()
        }
    }

    @objc func showHistoryFind() {
        let bar: TerminalHistoryFindBar
        if let existing = historyFindBar {
            bar = existing
        } else {
            let created = TerminalHistoryFindBar()
            created.translatesAutoresizingMaskIntoConstraints = false
            created.onQueryChanged = { [weak self] query in
                self?.historyScrollView.find(query, scrollToMatch: true, animated: true)
            }
            created.onPrevious = { [weak self] in
                _ = self?.historyScrollView.findPrevious(animated: true)
            }
            created.onNext = { [weak self] in
                _ = self?.historyScrollView.findNext(animated: true)
            }
            created.onDone = { [weak self] in
                self?.dismissHistoryFind()
            }
            addSubview(created)
            NSLayoutConstraint.activate([
                created.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                created.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                created.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 6),
                created.heightAnchor.constraint(equalToConstant: 44),
            ])
            historyFindBar = created
            bar = created
        }
        historyFindButton.isHidden = true
        bringSubviewToFront(bar)
        bar.focus()
    }

    func dismissHistoryFind() {
        let restoreFocus = (historyFindBar?.isSearchFieldFocused == true) && window != nil
        historyFindBar?.removeFromSuperview()
        historyFindBar = nil
        historyScrollView.clearFind()
        updateHistoryFindButtonVisibility()
        if restoreFocus {
            becomeFirstResponder()
        }
    }

    @objc private func handleLinkTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        handleTapPoint(gesture.location(in: self))
    }

    func handleTapPoint(_ point: CGPoint) {
        if !historyScrollView.isHidden, historyScrollView.hasSelection {
            historyScrollView.clearSelection()
            return
        }
        if let url = webURL(at: point) {
            onOpenLink?(url)
        } else if let path = hostMediaPath(at: point) {
            onOpenHostMedia?(path)
        }
    }

    func terminalDidRequestOpenURL(_ url: String, kind _: TerminalOpenURLKind) {
        if let webURL = TerminalLinkPolicy.url(for: url) {
            onOpenLink?(webURL)
        } else if let mediaPath = TerminalLinkPolicy.mediaPath(for: url) {
            onOpenHostMedia?(mediaPath)
        }
    }

    /// The one metrics source that still carries cell dimensions. Since
    /// GhosttyTerminal 1.4.0 the in-memory session's resize dispatches come
    /// from the engine's receive-resize callback, which reports the logical
    /// grid to the Host, while this delegate keeps `terminalCellSize` real so
    /// tap-to-cell mapping and touch-scroll row heights don't fall back to the
    /// 8×16 default.
    func terminalDidResize(_ size: TerminalGridMetrics) {
        dialogInteraction?.clear()
        terminalGridSize = (Int(size.columns), Int(size.rows))
        hasTerminalGridMetrics = true
        guard size.cellWidthPixels > 0, size.cellHeightPixels > 0 else { return }
        cellPixels = (Int(size.cellWidthPixels), Int(size.cellHeightPixels))
        reportCellPixels()
        let scale = window?.screen.nativeScale ?? traitCollection.displayScale
        guard scale > 0 else { return }
        terminalCellSize = CGSize(
            width: CGFloat(size.cellWidthPixels) / scale,
            height: CGFloat(size.cellHeightPixels) / scale)
        syncHistoryScrollMetrics()
        if let server = lastCmuxServerSize {
            updateCmuxSizeBadge(server: server)
        }
        finishFitMetrics()
        if callbackBridge.gridReportPhase != .live {
            callbackBridge.provideAuthoritativeDeferredSize(
                columns: Int(size.columns),
                rows: Int(size.rows))
        } else if window != nil && !defersLayoutForKeyboardTransition
            && callbackBridge.gridReportPhase == .live
            && bounds.width > 0 && bounds.height > 0
        {
            DispatchQueue.main.async { [weak self] in
                self?.reportCurrentGridIfNeeded()
            }
        }
    }

    private func reportCellPixels() {
        guard let cellPixels else { return }
        onCellPixelsChange?(cellPixels.width, cellPixels.height)
    }

    func terminalDidAttachSurface(_: TerminalSurface) {}

    func terminalDidDetachSurface() {
        removeOrphanedSurfaceLayers()
    }
}

private final class HistorySelectionEditMenuDelegate: NSObject, UIEditMenuInteractionDelegate {
    private let onCopy: @MainActor () -> Void

    init(onCopy: @escaping @MainActor () -> Void) {
        self.onCopy = onCopy
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        let onCopy = self.onCopy
        let copyAction = UIAction(
            title: String(localized: "Copy"),
            image: UIImage(systemName: "doc.on.doc")
        ) { _ in
            Task { @MainActor in
                onCopy()
            }
        }
        return UIMenu(children: [copyAction])
    }
}

@MainActor
private final class TouchScrollMomentumTicker: NSObject {
    private weak var terminal: HeelerTerminalView?

    init(_ terminal: HeelerTerminalView) {
        self.terminal = terminal
    }

    @objc func tick(_ displayLink: CADisplayLink) {
        guard let terminal else { return displayLink.invalidate() }
        terminal.advanceTouchScrollMomentum(displayLink)
    }
}
