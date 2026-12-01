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

/// The `[Image #N]` chips in Claude Code's input box, which is where a pasted
/// image path ends up (2.1.333 on a 52-column pane, measured 2026-12-01:
/// a path pasted alone becomes a chip within two seconds, appended to what
/// the box held; a path inside words stays text, hard-wrapped mid-word).
enum ClaudePasteChips {
    private static let chip = "[Image#]"

    /// What the box holds as it settles: no spaces, since the box wraps
    /// anywhere, and each chip without its number. Empty for an empty box;
    /// nil where the screen shows no box that takes text.
    static func settledBox(in screen: ANSIScreen, program: ChatProgram) -> String? {
        let text: String
        switch InputBoxStateDetector.detect(screen, program: program) {
        case .empty: text = ""
        case .text(let typed): text = typed
        default: return nil
        }
        return squeezed(text).replacing(#/\[Image#\d+\]/#, with: chip)
    }

    /// The box once Claude has rewritten a paste of `text` onto the box
    /// `before`: what was there, one chip per image path, then the lines
    /// that stay text. Nil when the paste holds no line that is an image
    /// path as Claude reads one: absolute or quoted, and nothing else on it.
    static func expectedBox(afterPasting text: String, onto before: String) -> String? {
        guard let paste = ClaudeImagePaste.parse(text, requiringPathSyntax: true) else { return nil }
        let rest = paste.remainingLines.map(squeezed).joined()
        return before + String(repeating: chip, count: paste.imagePaths.count) + rest
    }

    private static func squeezed(_ text: String) -> String {
        String(text.filter { !$0.isWhitespace })
    }
}
