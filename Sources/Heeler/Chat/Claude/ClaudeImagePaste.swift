import Foundation

/// How Claude Code takes image paths out of a paste (2.1.319, read in its
/// paste handler and observed live 2026-11-10), so Chat can tell what it
/// records for a send.
///
/// The paste is read a line at a time. A line that splits, at each space
/// before a path, into paths alone gives up each image path as an image
/// and keeps each other path as a line of its own; any other line stays
/// whole, so an image path with words after it on its line stays text.
/// The input box then holds one `[Image #N]` per image, joined by spaces,
/// followed at once by the remaining lines that are not blank, joined by
/// line breaks. A path alone on the line above the words loses the line
/// break between them, and a path below them moves above them.
enum ClaudeImagePaste {
    struct Paste: Equatable, Sendable {
        var imagePaths: [String]
        var recordedText: String
        /// The lines that stay text, which the box shows after the chips.
        var remainingLines: [String] = []
    }

    /// The image paths Claude Code extracts from a paste of `text` and the
    /// prompt it records once each `[Image #N]` is put back as its path;
    /// nil when no line gives up an image. It assumes Claude Code can read
    /// every image path, as it can a staged image; one it cannot read stays
    /// text where it was.
    static func parse(_ text: String, requiringPathSyntax: Bool = false) -> Paste? {
        var images: [String] = []
        var lines: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let parts = line.split(separator: #/[ ](?=["']?(?:\/|[A-Za-z]:\\))/#).filter { !isBlank($0) }
            if parts.count > 1, !parts.allSatisfy(isPathLike) {
                lines.append(line)
                continue
            }
            for part in parts {
                if let path = imagePath(part), !requiringPathSyntax || isPathLike(part) {
                    images.append(path)
                } else {
                    lines.append(part)
                }
            }
        }
        guard !images.isEmpty else { return nil }
        let recordedText = (images.joined(separator: " ") + lines.joined(separator: "\n"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Paste(imagePaths: images, recordedText: recordedText, remainingLines: lines.map(String.init))
    }

    /// The prompt Claude Code records for a paste of `text`, with each
    /// `[Image #N]` back as the path it came from, as Chat restores a
    /// record; nil when no line gives up an image.
    static func recordedText(_ text: String) -> String? {
        parse(text)?.recordedText
    }

    /// Whether a piece of a line reads as a path: quoted, or an absolute
    /// path with no unescaped space unless it names an image.
    private static func isPathLike(_ part: Substring) -> Bool {
        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(#/^(["'])(?:\/[^\/\r]+\/|[A-Za-z]:\\|\\\\)[^\r]*\1$/#) { return true }
        guard trimmed.contains(#/^(?:\/(?!\/)[^ \r\\\/]*(?:\\.[^ \r\\\/]*)*\/|[A-Za-z]:\\|\\\\)[^\r]*$/#) else {
            return false
        }
        return !trimmed.contains(#/[^\\][ ]/#) || imagePath(part) != nil
    }

    /// The image file a piece of a line names, unquoted and unescaped as
    /// Claude Code reads it; nil when it does not end in an image extension.
    private static func imagePath(_ part: Substring) -> String? {
        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
        var unquoted = Substring(trimmed)
        if let first = trimmed.first, first == "\"" || first == "'", trimmed.last == first {
            unquoted = unquoted.dropFirst().dropLast()
        }
        let path = unescaped(unquoted)
        return path.contains(#/\.(?:png|jpe?g|gif|webp)$/#.ignoresCase()) ? path : nil
    }

    /// `text` with each backslash escape replaced by the character it
    /// escapes; a trailing backslash stays.
    private static func unescaped(_ text: Substring) -> String {
        var result = ""
        var characters = text.makeIterator()
        while let character = characters.next() {
            guard character == "\\" else {
                result.append(character)
                continue
            }
            result.append(characters.next() ?? "\\")
        }
        return result
    }

    private static func isBlank(_ text: Substring) -> Bool {
        text.allSatisfy { $0.isWhitespace }
    }
}

/// What Claude Code's input box should show after a paste, and whether it
/// does (2.1.333 on a 52-column pane, measured 2026-12-01): a path pasted
/// alone becomes an `[Image #N]` chip within two seconds, appended to what
/// the box held; a path inside words stays text, hard-wrapped mid-word.
///
/// The text is compared exactly, chip numbers included, with one exception:
/// where two rows meet the box may have consumed the space, or nothing,
/// between them, and that is allowed only where the row's width proves a
/// wrap. Numbers of chips the paste is expected to make are the only wildcard.
enum ClaudeBoxDraft {
    enum Element: Equatable, Sendable {
        case character(Character)
        case digits
        /// A space Claude may or may not put between two parts it joins.
        case optionalSpace
    }

    /// Alternative boxes a paste may leave, any of which is right.
    struct Expectation: Equatable, Sendable {
        let alternatives: [[Element]]
    }

    /// The rows of text the box shows, empty for an empty box; nil where
    /// the screen shows no box that takes text.
    static func rows(in screen: ANSIScreen, program: ChatProgram) -> [String]? {
        switch InputBoxStateDetector.detect(screen, program: program) {
        case .empty: []
        case .text(let typed): typed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        default: nil
        }
    }

    /// How wide the text may run before the box wraps it: no more than the
    /// screen less the prompt and its margin, so a row at least this long
    /// may be a full one.
    static func width(of screen: ANSIScreen) -> Int { max(8, screen.columns - 4) }

    /// The box after `text` is pasted onto the box that showed `before`:
    /// what was there, then one chip per image path with the lines that stay
    /// text after them, or the text itself, or a `[Pasted text]` chip for it.
    /// Nil for a program that is not Claude Code.
    static func expectation(
        afterPasting text: String, onto before: [String], program: ChatProgram
    ) -> Expectation? {
        guard program == .claude else { return nil }
        let prefix = characters(before.joined(separator: " "))
        if let paste = ClaudeImagePaste.parse(text, requiringPathSyntax: true) {
            var shown = prefix
            for _ in paste.imagePaths {
                if !shown.isEmpty { shown.append(.optionalSpace) }
                shown += imageChip
            }
            let rest = rows(of: paste.remainingLines.joined(separator: "\n"))
            if !rest.isEmpty { shown += [.optionalSpace] + characters(rest.joined(separator: "\n")) }
            return Expectation(alternatives: [shown])
        }
        let lines = rows(of: text)
        guard !lines.isEmpty else { return nil }
        let chip = characters("[Pasted text #")
        let counts = characters(" +") + [.digits]
        let chips = [
            prefix + chip + [.digits] + characters("]"),
            prefix + chip + [.digits] + counts + characters(" lines]"),
            prefix + chip + [.digits] + counts + characters(" line]"),
        ]
        // A paste this long is always a chip, and matching it character by
        // character would recurse as deep as it is long.
        let literal = lines.joined(separator: "\n")
        return Expectation(alternatives: literal.count > maximumLiteral ? chips : [prefix + characters(literal)] + chips)
    }

    /// Whether `rows`, as the box shows them, are one of the expected boxes.
    static func matches(_ expectation: Expectation, rows: [String], width: Int) -> Bool {
        let shown = rows.map(Array.init)
        return expectation.alternatives.contains { elements in
            Matcher(elements: elements, rows: shown, width: width).matches(0, 0, 0)
        }
    }

    private static let maximumLiteral = 1500

    private static let imageChip = characters("[Image #") + [.digits] + characters("]")

    private static func characters(_ text: String) -> [Element] {
        text.map { .character($0) }
    }

    /// The lines of `text` as the box shows rows: trimmed, none blank.
    private static func rows(of text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private struct Matcher {
        let elements: [Element]
        let rows: [[Character]]
        let width: Int

        func matches(_ element: Int, _ row: Int, _ column: Int) -> Bool {
            guard row < rows.count else { return optionalOnly(from: element) }
            guard column < rows[row].count else { return crossesBoundary(element, row) }
            guard element < elements.count else { return false }
            switch elements[element] {
            case .character(let expected):
                return rows[row][column] == expected && matches(element + 1, row, column + 1)
            case .digits:
                var end = column
                while end < rows[row].count, rows[row][end].isASCII, rows[row][end].isNumber {
                    end += 1
                    if matches(element + 1, row, end) { return true }
                }
                return false
            case .optionalSpace:
                if rows[row][column] == " ", matches(element + 1, row, column + 1) { return true }
                return matches(element + 1, row, column)
            }
        }

        private func optionalOnly(from element: Int) -> Bool {
            elements[element...].allSatisfy { $0 == .optionalSpace }
        }

        /// Row `row` is used up. What the box left between it and the next
        /// row is either a real line break, or a space or nothing it proves.
        private func crossesBoundary(_ element: Int, _ row: Int) -> Bool {
            guard row + 1 < rows.count else { return optionalOnly(from: element) }
            if element < elements.count {
                switch elements[element] {
                case .character("\n"):
                    if matches(element + 1, row + 1, 0) { return true }
                case .character(" "):
                    if wrapsAtSpace(row), matches(element + 1, row + 1, 0) { return true }
                case .optionalSpace:
                    if wrapsAtSpace(row), matches(element + 1, row + 1, 0) { return true }
                    return matches(element + 1, row, rows[row].count)
                default: break
                }
            }
            return rows[row].count >= width && matches(element, row + 1, 0)
        }

        /// The next row's first word would not have fitted on this one.
        private func wrapsAtSpace(_ row: Int) -> Bool {
            let word = rows[row + 1].prefix { $0 != " " }.count
            return rows[row].count + 1 + word > width
        }
    }
}
