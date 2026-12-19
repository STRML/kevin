import Foundation

/// Turns streaming model text into natural spoken sentences. Markdown code
/// fences, backticks, links, URLs, and long raw paths never reach speech, and
/// sentence boundaries wait for the character after punctuation so decimals,
/// versions, and abbreviations stay intact.
struct SentenceStreamSplitter {
    private var buffer = ""
    private var emittedCount = 0

    mutating func append(_ delta: String) -> [String] {
        guard !delta.isEmpty else { return [] }
        buffer += delta
        return drain(final: false)
    }

    mutating func finish() -> [String] {
        var output = drain(final: true)
        let remaining = Self.spokenText(from: buffer)
        buffer = ""
        if !remaining.isEmpty {
            output.append(remaining)
            emittedCount += 1
        }
        return output
    }

    private mutating func drain(final: Bool) -> [String] {
        var output: [String] = []
        while !buffer.isEmpty {
            let end = Self.boundaryEnd(in: buffer, final: final)
                ?? (!final ? Self.earlyClauseBoundaryEnd(in: buffer, isFirstChunk: emittedCount == 0) : nil)
            guard let end else { break }
            let raw = String(buffer[buffer.startIndex..<end])
            buffer = String(buffer[end...])
            let spoken = Self.spokenText(from: raw)
            if !spoken.isEmpty {
                output.append(spoken)
                emittedCount += 1
            }
        }
        return output
    }

    /// Cuts time-to-first-audio by emitting the opening clause as soon as a
    /// natural pause (comma, semicolon, colon, dash) arrives after a short
    /// prefix, or once a long opening run-on crosses 60 characters at a word
    /// break. Subsequent long clauses also break cleanly around 110 characters
    /// so on-device TTS never stalls on a giant paragraph.
    private static func earlyClauseBoundaryEnd(in text: String, isFirstChunk: Bool) -> String.Index? {
        guard !text.contains("```"), !text.contains("~~~") else { return nil }
        let minimumForClause = isFirstChunk ? 14 : 96
        let softWordLimit = isFirstChunk ? 44 : 180
        var count = 0
        var index = text.startIndex
        let end = text.endIndex
        while index < end {
            let ch = text[index]
            count += 1
            let nextIdx = text.index(after: index)
            if count >= minimumForClause,
                ch == "," || ch == ";" || ch == ":" || ch == "\u{2014}" || ch == "\u{2013}",
                nextIdx < end,
                text[nextIdx].isWhitespace
            {
                var boundary = nextIdx
                while boundary < end, text[boundary].isWhitespace {
                    boundary = text.index(after: boundary)
                }
                return boundary
            }
            if count >= softWordLimit, ch.isWhitespace {
                var boundary = nextIdx
                while boundary < end, text[boundary].isWhitespace {
                    boundary = text.index(after: boundary)
                }
                return boundary
            }
            index = nextIdx
        }
        return nil
    }

    // MARK: Boundary scanning

    private static let closingCharacters: Set<Character> = [
        "\"", "'", "\u{201D}", "\u{2019}", ")", "]", "\u{00BB}",
    ]

    private static let abbreviations: Set<String> = [
        "e.g", "i.e", "etc", "vs", "mr", "mrs", "ms", "dr", "prof", "sr", "jr",
        "st", "no", "fig", "approx", "dept", "inc", "ltd", "co", "corp", "vol",
        "pp", "p", "al", "u.s", "a.m", "p.m", "ph.d",
    ]

    private static func boundaryEnd(in text: String, final: Bool) -> String.Index? {
        let end = text.endIndex
        var index = text.startIndex
        var atLineStart = true
        var activeFence: String?

        while index < end {
            if atLineStart {
                var look = index
                while look < end, text[look] == " " || text[look] == "\t" {
                    look = text.index(after: look)
                }
                let suffix = text[look...]
                if suffix.hasPrefix("```") {
                    if activeFence == nil {
                        activeFence = "```"
                    } else if activeFence == "```" {
                        activeFence = nil
                    }
                    if let newline = suffix.firstIndex(where: { $0.isNewline }) {
                        index = text.index(after: newline)
                        atLineStart = true
                        continue
                    }
                    return nil
                }
                if suffix.hasPrefix("~~~") {
                    if activeFence == nil {
                        activeFence = "~~~"
                    } else if activeFence == "~~~" {
                        activeFence = nil
                    }
                    if let newline = suffix.firstIndex(where: { $0.isNewline }) {
                        index = text.index(after: newline)
                        atLineStart = true
                        continue
                    }
                    return nil
                }
            }

            let character = text[index]
            if character.isNewline {
                if activeFence == nil {
                    return text.index(after: index)
                }
                atLineStart = true
                index = text.index(after: index)
                continue
            }
            atLineStart = false

            guard activeFence == nil, character == "." || character == "!" || character == "?" else {
                index = text.index(after: index)
                continue
            }

            var cursor = text.index(after: index)
            while cursor < end, isBoundaryPunctuation(text[cursor]) {
                cursor = text.index(after: cursor)
            }
            while cursor < end, closingCharacters.contains(text[cursor]) {
                cursor = text.index(after: cursor)
            }
            guard cursor < end else {
                return final ? cursor : nil
            }
            let next = text[cursor]
            guard next.isWhitespace else {
                index = cursor
                continue
            }
            if character == "." && isAbbreviation(before: index, in: text) {
                index = text.index(after: index)
                continue
            }
            var boundary = cursor
            while boundary < end, text[boundary].isWhitespace {
                boundary = text.index(after: boundary)
            }
            return boundary
        }
        return nil
    }

    private static func isBoundaryPunctuation(_ character: Character) -> Bool {
        character == "." || character == "!" || character == "?"
    }

    private static func isAbbreviation(before index: String.Index, in text: String) -> Bool {
        var start = index
        while start > text.startIndex {
            let previous = text.index(before: start)
            let character = text[previous]
            if character.isLetter || character.isNumber || character == "." {
                start = previous
            } else {
                break
            }
        }
        let token = String(text[start..<index]).lowercased()
        guard !token.isEmpty else { return false }
        if abbreviations.contains(token) { return true }
        if token.count == 1, token.first?.isLetter == true {
            return true
        }
        return false
    }

    // MARK: Spoken prose conversion

    static func spokenText(from raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = raw
        if text.contains("```") {
            text = apply(Self.backtickFenceRegex, in: text, with: " ")
            text = apply(Self.backtickUnclosedRegex, in: text, with: " ")
        }
        if text.contains("~~~") {
            text = apply(Self.tildeFenceRegex, in: text, with: " ")
            text = apply(Self.tildeUnclosedRegex, in: text, with: " ")
        }
        if text.contains("![") {
            text = apply(Self.imageLinkRegex, in: text, with: "")
        }
        text = apply(Self.markdownLinkRegex, in: text, with: "$1")
        text = text.replacingOccurrences(of: "`", with: "")
        text = apply(Self.httpURLRegex, in: text, with: "")
        text = apply(Self.wwwURLRegex, in: text, with: "")
        text = replacingLongPaths(in: text)
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = apply(Self.headingRegex, in: text, with: "")
        text = apply(Self.bulletRegex, in: text, with: "")
        text = apply(Self.blockquoteRegex, in: text, with: "")
        text = apply(Self.whitespaceRegex, in: text, with: " ")
        text = apply(Self.spaceBeforePunctRegex, in: text, with: "$1")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let backtickFenceRegex = try? NSRegularExpression(pattern: #"(?s)```.*?```"#)
    private static let tildeFenceRegex = try? NSRegularExpression(pattern: #"(?s)~~~.*?~~~"#)
    private static let backtickUnclosedRegex = try? NSRegularExpression(pattern: #"(?s)```.*$"#)
    private static let tildeUnclosedRegex = try? NSRegularExpression(pattern: #"(?s)~~~.*$"#)
    private static let imageLinkRegex = try? NSRegularExpression(pattern: #"!\[[^\]]*\]\([^)]*\)"#)
    private static let markdownLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]*\)"#)
    private static let httpURLRegex = try? NSRegularExpression(pattern: #"https?://[^\s<>()]+"#)
    private static let wwwURLRegex = try? NSRegularExpression(pattern: #"www\.[^\s<>()]+"#)
    private static let headingRegex = try? NSRegularExpression(pattern: #"(?m)^[ \t]*#{1,6}[ \t]+"#)
    private static let bulletRegex = try? NSRegularExpression(pattern: #"(?m)^[ \t]*[-*+][ \t]+"#)
    private static let blockquoteRegex = try? NSRegularExpression(pattern: #"(?m)^[ \t]*>[ \t]*"#)
    private static let whitespaceRegex = try? NSRegularExpression(pattern: #"\s+"#)
    private static let spaceBeforePunctRegex = try? NSRegularExpression(pattern: #"\s+([.,!?;:])"#)
    private static let longPathRegexes: [NSRegularExpression] = [
        #"[A-Za-z0-9._@+~-]*(?:/[A-Za-z0-9._@+-]+){2,}/?"#,
        #"[A-Za-z]:\\[^\s]+"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static func replacingLongPaths(in text: String) -> String {
        guard text.contains("/") || text.contains("\\") else { return text }
        var result = text
        for regex in longPathRegexes {
            let original = result
            let nsRange = NSRange(original.startIndex..<original.endIndex, in: original)
            let matches = regex.matches(in: original, options: [], range: nsRange)
            guard !matches.isEmpty else { continue }
            let mutable = NSMutableString(string: original)
            for match in matches.reversed() {
                guard match.range.length >= 20 else { continue }
                mutable.replaceCharacters(in: match.range, with: "a path")
            }
            result = mutable as String
        }
        return result
    }

    private static func apply(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: template)
    }
}
