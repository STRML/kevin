import Foundation

/// Strips the animated status glyphs coding agents prepend to their
/// terminal titles (Claude Code's moon-phase and spark spinners, braille
/// spinners, Codex/OpenCode/Gemini CLI glyphs, and Oh My Pi / Pi's `π ⠋`
/// prefix spinner) — herdr's `terminal_title_stripped` removes its own glyphs
/// but not every agent's. Display-layer only: legitimate title text and
/// mid-title symbols stay intact.
enum TerminalTitleGlyphs {
    /// The title without leading status glyphs or harness-prefixed spinner
    /// glyphs (`π ⠋ ...`, `π-work ⠹ ...`, `OC | ⠋ ...`). A title that was
    /// nothing but glyphs comes back empty.
    static func strip(_ title: String) -> String {
        var text = Substring(title)
        text = dropLeadingGlyphs(text)
        if let stripped = dropHarnessPrefixedSpinners(text) {
            return stripped
        }
        return String(text)
    }

    /// True when `title` carries an animated working spinner glyph in the
    /// leading slot or immediately after a harness prefix (`π `, `π-<profile> `,
    /// `OC | `). Static idle glyphs such as Gemini's `◇` or plain circles do
    /// not count as active spinners.
    static func hasSpinner(_ title: String) -> Bool {
        var text = Substring(title)
        while let first = text.first, first.isWhitespace {
            text = text.dropFirst()
        }
        var leading = text
        while let first = leading.first {
            if isAnimatedSpinnerGlyph(first) {
                let after = leading.dropFirst()
                if after.isEmpty || after.first?.isWhitespace == true || after.first.map(isAnyLeadingStatusGlyph) == true {
                    return true
                }
                return false
            }
            if isAnyLeadingStatusGlyph(first) || first.isWhitespace {
                leading = leading.dropFirst()
            } else {
                break
            }
        }
        guard let (_, afterPrefix) = splitHarnessPrefix(leading) else { return false }
        guard let first = afterPrefix.first, isAnimatedSpinnerGlyph(first) else { return false }
        let rest = afterPrefix.dropFirst()
        return rest.isEmpty || rest.first?.isWhitespace == true || rest.first.map(isAnyLeadingStatusGlyph) == true
    }

    private static func dropLeadingGlyphs(_ input: Substring) -> Substring {
        var text = input
        while let first = text.first {
            if first.isWhitespace {
                text = text.dropFirst()
                continue
            }
            if isAlwaysStrippedLeadingGlyph(first) {
                text = text.dropFirst()
                continue
            }
            if isSeparatedLeadingStatusGlyph(first) {
                let rest = text.dropFirst()
                if rest.isEmpty || rest.first?.isWhitespace == true || rest.first.map(isAnyLeadingStatusGlyph) == true {
                    text = rest
                    continue
                }
            }
            break
        }
        return text
    }

    /// Strips spinner glyphs placed immediately after a known harness prefix:
    /// - Oh My Pi / Pi: `π <spinner> <title>` or `π-<profile> <spinner> <title>`
    /// - OpenCode: `OC | <spinner> <title>`
    private static func dropHarnessPrefixedSpinners(_ text: Substring) -> String? {
        guard let (prefix, afterPrefix) = splitHarnessPrefix(text) else { return nil }
        var rest = afterPrefix
        var dropped = false
        while let first = rest.first {
            if isAnyLeadingStatusGlyph(first) {
                let next = rest.dropFirst()
                if next.isEmpty || next.first?.isWhitespace == true || next.first.map(isAnyLeadingStatusGlyph) == true {
                    rest = next
                    dropped = true
                    while let ws = rest.first, ws.isWhitespace { rest = rest.dropFirst() }
                    continue
                }
            }
            break
        }
        guard dropped else { return nil }
        if rest.isEmpty {
            return String(prefix)
        }
        return "\(prefix) \(rest)"
    }

    /// Splits a known harness title prefix (`π`, `π-<profile>`, or `OC |`)
    /// followed by whitespace, returning `(prefix, remainderAfterWhitespace)`.
    private static func splitHarnessPrefix(_ text: Substring) -> (prefix: Substring, rest: Substring)? {
        if text.hasPrefix("OC |") {
            let afterMarker = text.dropFirst(4)
            guard afterMarker.first?.isWhitespace == true else { return nil }
            let rest = afterMarker.drop(while: \.isWhitespace)
            return (text.prefix(4), rest)
        }
        guard text.first == "π" else { return nil }
        var end = text.index(after: text.startIndex)
        if end < text.endIndex, text[end] == "-" {
            var cursor = text.index(after: end)
            while cursor < text.endIndex, !text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            guard cursor > text.index(after: end) else { return nil }
            end = cursor
        }
        guard end < text.endIndex, text[end].isWhitespace else { return nil }
        let prefix = text[..<end]
        let rest = text[end...].drop(while: \.isWhitespace)
        return (prefix, rest)
    }

    private static func isAnyLeadingStatusGlyph(_ character: Character) -> Bool {
        isAlwaysStrippedLeadingGlyph(character) || isSeparatedLeadingStatusGlyph(character)
    }

    /// Glyphs already unconditionally stripped at the leading edge (backwards-compatible).
    private static func isAlwaysStrippedLeadingGlyph(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1,
            let scalar = character.unicodeScalars.first
        else { return false }
        switch scalar.value {
        case 0x2800...0x28FF: return true  // braille spinner frames (OMP, Pi, Codex, Claude, Gemini, OpenCode)
        case 0x25D0...0x25D3: return true  // ◐◑◒◓ moon-phase spinner (Claude)
        case 0x25F4...0x25F7: return true  // ◴◵◶◷ quarter-circle spinner (Codex / CLI spinners)
        case 0x25CB...0x25CF: return true  // ○◌◍◎● circle frames
        case 0x2722, 0x2731, 0x2733, 0x2736, 0x273B, 0x273D:
            return true  // ✢✱✳✶✻✽ spark frames (Claude)
        default: return false
        }
    }

    /// Status glyphs stripped only when followed by whitespace, another status
    /// glyph, or end-of-title so legitimate words starting with them stay intact.
    private static func isSeparatedLeadingStatusGlyph(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1,
            let scalar = character.unicodeScalars.first
        else { return false }
        switch scalar.value {
        case 0x00B7: return true  // · middle-dot frame (Claude)
        case 0x25C7: return true  // ◇ ready/idle diamond (Gemini CLI)
        case 0x2726, 0x2727: return true  // ✦✧ active star frames (Gemini CLI / OpenCode)
        default: return false
        }
    }

    /// Subset of glyphs that specifically indicate an active animated spinner.
    private static func isAnimatedSpinnerGlyph(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1,
            let scalar = character.unicodeScalars.first
        else { return false }
        switch scalar.value {
        case 0x2800...0x28FF: return true  // braille spinner frames
        case 0x25D0...0x25D3: return true  // ◐◑◒◓ moon-phase spinner
        case 0x25F4...0x25F7: return true  // ◴◵◶◷ quarter-circle spinner
        case 0x2722, 0x2726, 0x2727, 0x2731, 0x2733, 0x2736, 0x273B, 0x273D:
            return true  // ✢✦✧✱✳✶✻✽ working spark/star frames
        default: return false
        }
    }
}
