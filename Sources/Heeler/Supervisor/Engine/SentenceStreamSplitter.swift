import Foundation

/// Turns streaming model text into natural spoken sentences. Markdown code
/// fences, backticks, links, URLs, and long raw paths never reach speech, and
/// sentence boundaries wait for the character after punctuation so decimals,
/// versions, and abbreviations stay intact.
struct SentenceStreamSplitter {
    private var buffer = ""

    mutating func append(_ delta: String) -> [String] {
        guard !delta.isEmpty else { return [] }
        buffer += delta
        return drain(final: false)
    }

    mutating func finish() -> [String] {
        var output = drain(final: true)
        let remaining = Self.spokenText(from: buffer)
        buffer = ""
        if !remaining.isEmpty { output.append(remaining) }
        return output
    }

    private mutating func drain(final: Bool) -> [String] {
        var output: [String] = []
        while !buffer.isEmpty {
            guard let end = Self.boundaryEnd(in: buffer, final: final) else { break }
            let raw = String(buffer[buffer.startIndex..<end])
            buffer = String(buffer[end...])
            let spoken = Self.spokenText(from: raw)
            if !spoken.isEmpty { output.append(spoken) }
        }
        return output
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
        text = replace(#"(?s)```.*?```"#, in: text, with: " ")
        text = replace(#"(?s)~~~.*?~~~"#, in: text, with: " ")
        text = replace(#"(?s)```.*$"#, in: text, with: " ")
        text = replace(#"(?s)~~~.*$"#, in: text, with: " ")
        text = replace(#"!\[[^\]]*\]\([^)]*\)"#, in: text, with: "")
        text = replace(#"\[([^\]]+)\]\([^)]*\)"#, in: text, with: "$1")
        text = text.replacingOccurrences(of: "`", with: "")
        text = replace(#"https?://[^\s<>()]+"#, in: text, with: "")
        text = replace(#"www\.[^\s<>()]+"#, in: text, with: "")
        text = replacingLongPaths(in: text)
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = replace(#"(?m)^[ \t]*#{1,6}[ \t]+"#, in: text, with: "")
        text = replace(#"(?m)^[ \t]*[-*+][ \t]+"#, in: text, with: "")
        text = replace(#"(?m)^[ \t]*>[ \t]*"#, in: text, with: "")
        text = replace(#"\s+"#, in: text, with: " ")
        text = replace(#"\s+([.,!?;:])"#, in: text, with: "$1")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replacingLongPaths(in text: String) -> String {
        let patterns = [
            #"[A-Za-z0-9._@+~-]*(?:/[A-Za-z0-9._@+-]+){2,}/?"#,
            #"[A-Za-z]:\\[^\s]+"#,
        ]
        var result = text
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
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

    private static func replace(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: template)
    }
}
