import Foundation

/// Positively recognizes the stock Pi rule editor above its footer and OMP's
/// box/band composers. Custom extension editors, completion lists, Vim
/// cursors and other OMP composer shapes remain in the terminal rather than
/// guessing Enter's role.
enum PiInputBoxDetector {
    /// Returns a hard hold (draft, shell mode, or OMP working turn) that
    /// `Send Anyway` must never override even when an overlay is also visible.
    static func hardHold(in screen: ANSIScreen, program: ChatProgram) -> InputBoxState? {
        let state = detect(screen, program: program, ignoringOverlay: true)
        return (!state.isSendable && !state.allowsSendAnyway) ? state : nil
    }

    static func detect(
        _ screen: ANSIScreen, program: ChatProgram, ignoringOverlay: Bool = false
    ) -> InputBoxState {
        if program == .omp, let band = ompBand(screen, ignoringOverlay: ignoringOverlay) { return band }
        let rows = screen.rows
        // Prefer the last editor on screen; rules in a tool's output above
        // it must never be mistaken for the input box.
        for bottom in rows.indices.reversed() {
            let end = rows[bottom].trimmedText
            let isRule = rule(end)
            let isBox = program == .omp && end.hasPrefix("╰") && end.hasSuffix("╯")
            guard isRule || isBox else { continue }
            var top = bottom - 1
            while top >= 0, bottom - top <= 12 {
                let start = rows[top].trimmedText
                if (isRule && (rule(start) || (program == .pi && piWorkingRule(start))))
                    || (isBox && start.hasPrefix("╭") && start.hasSuffix("╮"))
                {
                    break
                }
                top -= 1
            }
            guard top >= 0, bottom - top <= 12 else { continue }
            let input = isBox ? Array(rows[(top + 1)...bottom]) : Array(rows[(top + 1)..<bottom])
            guard !input.isEmpty else { continue }
            let hasCursor = input.contains { row in
                row.runs.contains { $0.style.isReverse }
                    || (program == .omp && row.text.contains("▏"))
            }
            guard hasCursor else { continue }
            if !ignoringOverlay {
                if program == .pi {
                    // Stock Pi's footer is a pwd row then a stats row, right
                    // under the editor; extension statuses may follow. A
                    // completion list draws between the editor and the footer.
                    guard let stats = rows.indices.dropFirst(bottom + 2).first(where: { piStats(rows[$0].trimmedText) })
                    else {
                        return .unknown(String(localized: "Pi's footer is not recognized. Continue in the Agent terminal."))
                    }
                    if stats != bottom + 2 { return .overlay(rows[bottom + 1].trimmedText) }
                } else {
                    // Every nonblank row below OMP's editors is footer chrome.
                    // Suggestions or an extension popup suspend sending.
                    for row in rows.dropFirst(bottom + 1) where !row.isBlank {
                        let text = row.trimmedText
                        if text.hasPrefix("❯") || text.hasPrefix(">") || text.hasPrefix("/")
                            || text.lowercased().contains("esc to") || text.lowercased().contains("escape to")
                        {
                            return .overlay(text)
                        }
                    }
                }
            }
            var text: [String] = []
            for row in input {
                var value = row.text
                if isBox {
                    let trimmed = value.trimmingCharacters(in: .whitespaces)
                    guard trimmed.hasPrefix("│") || trimmed.hasPrefix("╰") else {
                        return .unknown(String(localized: "The OMP editor is not recognized."))
                    }
                    value = String(trimmed.dropFirst())
                    if value.last == "│" || value.last == "╯" { value.removeLast() }
                    if value.hasPrefix("─") { value.removeFirst() }
                    if value.hasSuffix("─") { value.removeLast() }
                }
                // OMP's software insertion caret is chrome, not input.
                if program == .omp, value.trimmingCharacters(in: .whitespaces) == "▏" { value = "" }
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { text.append(trimmed) }
            }
            let draft = text.joined(separator: "\n")
            if draft.hasPrefix("!") { return .shellMode(draft) }
            // Pi's empty editor is exactly one row; extra blank rows are
            // newlines the user typed.
            if draft.isEmpty, program == .pi, input.count != 1 { return .text(draft) }
            return draft.isEmpty ? .empty(placeholder: nil) : .text(draft)
        }
        return .unknown(
            String(localized: "The \(program == .pi ? "Pi" : "Oh My Pi") input box is not recognized. Continue in the Agent terminal."))
    }

    /// OMP draws its composer either as a filled status band followed by an
    /// unboxed `╰─ ` prompt, or (OMP 19.x) as a boxed status band (`╭── ... ──╮`,
    /// optional `│ ... │` continuation rows, and `╰─ ... ─╯` prompt); `agent.read`
    /// and cmux omit the hardware cursor. Idle bands show `π > `, `π-<profile> > `,
    /// U+E0B6 + U+F0D57, or custom user-configured segments (such as starting
    /// directly with the model segment); a running turn shows a braille spinner
    /// with or without U+E0B6. Vim non-insert modes (`π N`), focused subagents
    /// (`@ ...`), ASCII `pi >`, and unknown `π-` variants stay unrecognized.
    private static func ompBand(_ screen: ANSIScreen, ignoringOverlay: Bool) -> InputBoxState? {
        if let boxed = ompBoxedBand(screen, ignoringOverlay: ignoringOverlay) {
            return boxed
        }
        let rows = screen.rows
        guard let prompt = rows.indices.last(where: { isOMPPrompt(rows[$0]) }), prompt > 0 else { return nil }
        let band = rows[prompt - 1]
        guard isOMPStatusBand(band) else { return nil }
        guard let isWorking = ompBandWorkingState(band, isBoxed: false) else { return nil }
        if !ignoringOverlay, prompt > 1, isPanelBottomBorder(rows[prompt - 2]) {
            return .overlay(rows[prompt - 2].trimmedText)
        }
        var lines: [String] = []
        for index in prompt..<rows.count {
            let row = rows[index]
            let value = index == prompt ? String(ompPromptText(row).dropFirst(3)) : row.text
            let text = value.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            // Suggestions/hints are not editor continuation rows. Unknown
            // chrome, such as the shell after OMP exits, also stays
            // non-sendable rather than being discarded.
            if index > prompt, !row.text.hasPrefix("   ") {
                if ignoringOverlay { break }
                return .overlay(text)
            }
            if text == "▏" { continue }
            lines.append(text)
        }
        let draft = lines.joined(separator: "\n")
        if draft.hasPrefix("!") { return .shellMode(draft) }
        if !draft.isEmpty { return .text(draft) }
        // Enter while a turn runs steers it, and OMP backgrounds a running
        // bash command to take the message.
        return isWorking ? .disabled(ompWorking) : .empty(placeholder: nil)
    }

    /// OMP 19.x boxed composer: a status-band top border (`╭── <segments> ──╮`
    /// or `┌── <segments> ──┐`), zero or more `│ ... │` rows, and a bottom
    /// prompt row (`╰─ ... ─╯` or `└─ ... ─┘`).
    private static func ompBoxedBand(_ screen: ANSIScreen, ignoringOverlay: Bool) -> InputBoxState? {
        let rows = screen.rows
        guard let (top, bottom) = ompBoxedComposerRange(in: rows) else { return nil }
        let band = rows[top]
        guard let isWorking = ompBandWorkingState(band, isBoxed: true) else { return nil }
        if !ignoringOverlay, top > 0, isPanelBottomBorder(rows[top - 1]) {
            return .overlay(rows[top - 1].trimmedText)
        }
        if !ignoringOverlay {
            for row in rows.dropFirst(bottom + 1) where !row.isBlank {
                return .overlay(row.trimmedText)
            }
        }
        var lines: [String] = []
        for index in (top + 1)...bottom {
            let text = ompBoxedLineText(rows[index], isBottom: index == bottom)
            guard !text.isEmpty, text != "▏" else { continue }
            lines.append(text)
        }
        let draft = lines.joined(separator: "\n")
        if draft.hasPrefix("!") { return .shellMode(draft) }
        if !draft.isEmpty { return .text(draft) }
        return isWorking ? .disabled(ompWorking) : .empty(placeholder: nil)
    }

    /// Returns `(top, bottom)` for the lowest boxed OMP status-band composer on
    /// screen, or nil when the screen does not end with one.
    static func ompBoxedComposerRange(in rows: [ScreenRow]) -> (top: Int, bottom: Int)? {
        for bottom in rows.indices.reversed() {
            if let top = ompBoxedComposerTop(in: rows, bottom: bottom) {
                return (top, bottom)
            }
        }
        return nil
    }

    /// If `rows[bottom]` is the bottom border of a boxed OMP status-band
    /// composer, returns the index of its top status-band border.
    static func ompBoxedComposerTop(in rows: [ScreenRow], bottom: Int) -> Int? {
        guard bottom > 0, bottom < rows.count else { return nil }
        let end = rows[bottom].trimmedText
        let rounded = end.hasPrefix("╰") && end.hasSuffix("╯")
        let square = end.hasPrefix("└") && end.hasSuffix("┘")
        guard rounded || square else { return nil }
        let topOpen: Character = rounded ? "╭" : "┌"
        let topClose: Character = rounded ? "╮" : "┐"
        let minTop = max(0, bottom - 12)
        var top = bottom - 1
        while top >= minTop {
            let candidate = rows[top].trimmedText
            if candidate.first == topOpen && candidate.last == topClose {
                return isOMPStatusBand(rows[top], isBoxed: true) ? top : nil
            }
            guard candidate.hasPrefix("│"), candidate.hasSuffix("│") else { return nil }
            top -= 1
        }
        return nil
    }

    /// Returns the status-band row of the active OMP composer (boxed or unboxed).
    static func ompStatusBandRow(in screen: ANSIScreen) -> ScreenRow? {
        let rows = screen.rows
        if let (top, _) = ompBoxedComposerRange(in: rows) {
            return rows[top]
        }
        if let prompt = rows.indices.last(where: { isOMPPrompt(rows[$0]) }), prompt > 0,
            isOMPStatusBand(rows[prompt - 1])
        {
            return rows[prompt - 1]
        }
        return nil
    }

    static let ompWorking = String(localized: "Oh My Pi is working. Send once it's idle, or steer from the terminal.")

    /// OMP's unboxed `╰─` prompt row under the status band.
    static func isOMPPrompt(_ row: ScreenRow) -> Bool {
        // herdr pads ANSI rows to the pane width; a trimmed read ends at `╰─`.
        row.text.hasPrefix("╰─ ") || row.text == "╰─"
    }

    private static func isPanelBottomBorder(_ row: ScreenRow) -> Bool {
        let text = row.trimmedText
        return (text.hasPrefix("╰") && text.hasSuffix("╯")) || (text.hasPrefix("└") && text.hasSuffix("┘"))
    }

    /// OMP's status band: a filled row with rules and a context gauge, or a
    /// narrow/boxed row with OMP statusline segment separators. Boxed OMP 19.x
    /// composers (`╭── ... ──╮` / `╰─ ... ─╯`) may draw their status border on
    /// the default terminal background without an explicit background fill.
    static func isOMPStatusBand(_ row: ScreenRow, isBoxed: Bool = false) -> Bool {
        if !isBoxed {
            guard row.runs.contains(where: { $0.style.background != nil }) else { return false }
        }
        if row.text.contains("─") && row.text.range(of: #"\d{1,3}%"#, options: .regularExpression) != nil {
            return true
        }
        let header = row.trimmedText
        guard hasStatusBandSeparator(header) else { return false }
        let isBoxedBorder =
            (header.hasPrefix("╭") && header.hasSuffix("╮"))
            || (header.hasPrefix("┌") && header.hasSuffix("┐"))
        if isBoxedBorder { return true }
        return ompIdleBand(header) || ompSpinnerBand(header)
    }

    private static func hasStatusBandSeparator(_ text: String) -> Bool {
        text.contains("\u{E0B1}") || text.contains("\u{E0B0}")
            || text.contains("\u{E0B2}") || text.contains("\u{E0B3}")
            || text.contains(" ▸ ") || text.contains(" ◂ ")
            || text.contains(" > ")
    }

    /// Returns `true` when the OMP status band indicates an active working turn,
    /// `false` when idle and ready for messages, or `nil` when unrecognized
    /// (such as Vim normal mode, a focused subagent, or ASCII `pi >`).
    private static func ompBandWorkingState(_ band: ScreenRow, isBoxed: Bool) -> Bool? {
        var header = band.trimmedText
        if isBoxed {
            header = stripBoxedBandFrame(header)
        }
        if ompSpinnerBand(header) { return true }
        if ompIdleBand(header) { return false }
        // Explicitly reject malformed π / Vim modes / ASCII preset / subagent focus / unknown nerd glyphs.
        if header.hasPrefix("π") || header.hasPrefix("pi ") || header == "pi"
            || header.hasPrefix("@") || header.hasPrefix("\u{E0B6}")
        {
            return nil
        }
        // User-configured statuslines (such as OMP 19.x starting directly with
        // the model segment, omitting the `π` segment) carry filled multi-segment
        // chrome.
        if isBoxed || hasStatusBandSeparator(header) {
            return false
        }
        return nil
    }

    private static func stripBoxedBandFrame(_ header: String) -> String {
        var text = Substring(header)
        if let first = text.first, first == "╭" || first == "┌" {
            text = text.dropFirst()
        }
        while let first = text.first, first == "─" || first.isWhitespace {
            text = text.dropFirst()
        }
        if let last = text.last, last == "╮" || last == "┐" {
            text = text.dropLast()
        }
        while let last = text.last, last == "─" || last.isWhitespace {
            text = text.dropLast()
        }
        return String(text)
    }

    private static func ompIdleBand(_ header: String) -> Bool {
        header.hasPrefix("\u{E0B6} \u{F0D57} ") || header.prefixMatch(of: #/π(?:-[^\s>]+)? > /#) != nil
    }

    private static func ompSpinnerBand(_ header: String) -> Bool {
        let scalars = Array(header.unicodeScalars.prefix(3))
        if scalars.count == 3, scalars[0] == "\u{E0B6}", scalars[1] == " ",
            (0x2800...0x28FF).contains(scalars[2].value)
        {
            return true
        }
        if scalars.count >= 2, (0x2800...0x28FF).contains(scalars[0].value),
            scalars[1] == " "
        {
            return true
        }
        return false
    }

    private static func ompBoxedLineText(_ row: ScreenRow, isBottom: Bool) -> String {
        // Strip right-aligned italic OMP hint if present before removing borders.
        let baseText = isBottom ? ompBoxedPromptText(row) : row.text
        var text = baseText.trimmingCharacters(in: .whitespaces)
        if isBottom {
            if text.hasPrefix("╰") || text.hasPrefix("└") { text.removeFirst() }
            if text.hasPrefix("─") { text.removeFirst() }
            if text.hasSuffix("╯") || text.hasSuffix("┘") { text.removeLast() }
            if text.hasSuffix("─") { text.removeLast() }
        } else {
            if text.hasPrefix("│") { text.removeFirst() }
            if text.hasSuffix("│") { text.removeLast() }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func ompBoxedPromptText(_ row: ScreenRow) -> String {
        var runs = row.runs
        while let last = runs.last, last.text.allSatisfy(ScreenRow.isBlank) { runs.removeLast() }
        var trailingBorder = ""
        if let last = runs.last {
            let trimmed = last.text.trimmingCharacters(in: .whitespaces)
            if trimmed == "─╯" || trimmed == "╯" || trimmed == "─┘" || trimmed == "┘" {
                trailingBorder = last.text
                runs.removeLast()
                while let tail = runs.last, tail.text.allSatisfy(ScreenRow.isBlank) { runs.removeLast() }
            }
        }
        guard let hint = runs.last, hint.style.isItalic,
            hint.text.range(of: #"(?:to change thinking effort|to see \d+ running agents?)\s*$"#,
                options: .regularExpression) != nil
        else { return row.text }
        var body = runs.dropLast().map(\.text).joined()
        var gap = 0
        while let last = body.last, ScreenRow.isBlank(last) || ompHintIcons.contains(last) {
            gap = ScreenRow.isBlank(last) ? gap + 1 : 0
            body.removeLast()
        }
        return gap >= 2 ? (body + trailingBorder) : row.text
    }

    /// The prompt row without OMP's right-aligned italic hint: before the
    /// first message, U+F0636 U+F0312 `to change thinking effort`, or ⇧⇥
    /// (U+21E7 U+21E5) in the unicode preset (18.13.3). Only a
    /// known hint set apart by at least two blanks is dropped; anything
    /// else stays part of the draft.
    private static func ompPromptText(_ row: ScreenRow) -> String {
        var runs = row.runs
        while let last = runs.last, last.text.allSatisfy(ScreenRow.isBlank) { runs.removeLast() }
        guard let hint = runs.last, hint.style.isItalic,
            hint.text.range(of: #"(?:to change thinking effort|to see \d+ running agents?)\s*$"#,
                options: .regularExpression) != nil
        else { return row.text }
        var body = runs.dropLast().map(\.text).joined()
        var gap = 0
        while let last = body.last, ScreenRow.isBlank(last) || ompHintIcons.contains(last) {
            gap = ScreenRow.isBlank(last) ? gap + 1 : 0
            body.removeLast()
        }
        return gap >= 2 ? body : row.text
    }

    private static let ompHintIcons: Set<Character> = ["\u{F0636}", "\u{F0312}", "\u{21E7}", "\u{21E5}"]

    /// Pi's footer stats: context use such as `0.0%/500k` or `?/200k`.
    /// Narrow panes cut the row with `...`, possibly before the gauge, so
    /// a cut row starting like the token, cost or gauge fields also counts.
    private static func piStats(_ text: String) -> Bool {
        if text.range(of: #"(?:\d+\.\d%|\?)/\d+(?:\.\d+)?[kM]?"#, options: .regularExpression) != nil { return true }
        guard text.hasSuffix("..."), let first = text.first else { return false }
        return first.isNumber || "↑↓RWC$?".contains(first)
    }

    private static func rule(_ text: String) -> Bool {
        text.count >= 10 && text.allSatisfy { $0 == "─" }
    }

    /// Pi's top rule while a turn runs, `── ⠸ Working ───`: a braille
    /// spinner and a label set into it, which extensions may reword. Enter
    /// then steers the turn. A scrolled editor's `↑ N more` rule is not
    /// one, so a draft too long to show never reads as empty.
    private static func piWorkingRule(_ text: String) -> Bool {
        text.range(of: "^──+ [\u{2800}-\u{28FF}] .+ ─+$", options: .regularExpression) != nil
    }
}
