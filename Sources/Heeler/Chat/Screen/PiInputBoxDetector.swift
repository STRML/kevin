import Foundation

/// Positively recognizes the stock Pi rule editor above its footer and OMP's
/// box/band composers. Custom extension editors, completion lists, Vim
/// cursors and other OMP composer shapes remain in the terminal rather than
/// guessing Enter's role.
enum PiInputBoxDetector {
    /// Returns a hard hold (draft or shell mode) that `Send Anyway` must never
    /// override even when an overlay is also visible.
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
            var boxedNonEmptyRows: [(row: ScreenRow, runs: [ScreenRun])] = []
            for row in input {
                if isBox {
                    let trimmed = row.text.trimmingCharacters(in: .whitespaces)
                    guard trimmed.hasPrefix("│") || trimmed.hasPrefix("╰") else {
                        return .unknown(String(localized: "The OMP editor is not recognized."))
                    }
                    let innerRuns = ompBoxedLineRuns(row, isBottom: trimmed.hasPrefix("╰"))
                    let value = innerRuns.map(\.text).joined().trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty, value != "▏" {
                        text.append(value)
                        boxedNonEmptyRows.append((row, innerRuns))
                    }
                    continue
                }
                var value = row.text
                // OMP's software insertion caret is chrome, not input.
                if program == .omp, value.trimmingCharacters(in: .whitespaces) == "▏" { value = "" }
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { text.append(trimmed) }
            }
            let draft = text.joined(separator: "\n")
            if draft.hasPrefix("!") { return .shellMode(draft) }
            if program == .omp, isBox, boxedNonEmptyRows.count == 1, let only = boxedNonEmptyRows.first,
                let ghost = ompGhostText(
                    from: only.runs,
                    gutterIsDim: only.row.visibleRuns.first?.style.isDim == true,
                    bandDimColor: nil,
                    bandIsLight: nil)
            {
                return .empty(placeholder: ghost)
            }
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
        let promptRow = rows[prompt]
        let promptRuns = ompPromptRuns(promptRow)
        let promptText = promptRuns.map(\.text).joined().trimmingCharacters(in: .whitespaces)
        var continuationLines: [String] = []
        for index in (prompt + 1)..<rows.count {
            let row = rows[index]
            let text = row.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            // Suggestions/hints are not editor continuation rows. Unknown
            // chrome, such as the shell after OMP exits, also stays
            // non-sendable rather than being discarded.
            if !row.text.hasPrefix("   ") {
                if ignoringOverlay { break }
                return .overlay(text)
            }
            if text == "▏" { continue }
            continuationLines.append(text)
        }
        let hasPromptText = !promptText.isEmpty && promptText != "▏"
        if continuationLines.isEmpty, hasPromptText, !promptText.hasPrefix("!"),
            let ghost = ompGhostText(
                from: promptRuns,
                gutterIsDim: isOMPGutterDim(promptRow, columnLimit: 3),
                bandDimColor: ompBandDimColor(in: band, isWorking: isWorking),
                bandIsLight: ompBandIsLight(in: band))
        {
            return .empty(placeholder: ghost)
        }
        var lines: [String] = []
        if hasPromptText { lines.append(promptText) }
        lines.append(contentsOf: continuationLines)
        let draft = lines.joined(separator: "\n")
        if draft.hasPrefix("!") { return .shellMode(draft) }
        if !draft.isEmpty { return .text(draft) }
        return .empty(placeholder: nil)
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
        var nonEmptyRows: [(row: ScreenRow, runs: [ScreenRun], text: String)] = []
        for index in (top + 1)...bottom {
            let row = rows[index]
            let runs = ompBoxedLineRuns(row, isBottom: index == bottom)
            let text = runs.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, text != "▏" else { continue }
            if index == top + 1, index < bottom, Self.isOMPStatusSubRow(text) {
                continue
            }
            nonEmptyRows.append((row, runs, text))
        }
        if nonEmptyRows.count == 1, let only = nonEmptyRows.first, !only.text.hasPrefix("!"),
            let ghost = ompGhostText(
                from: only.runs,
                gutterIsDim: only.row.visibleRuns.first?.style.isDim == true,
                bandDimColor: ompBandDimColor(in: band, isWorking: isWorking),
                bandIsLight: ompBandIsLight(in: band))
        {
            return .empty(placeholder: ghost)
        }
        let draft = nonEmptyRows.map(\.text).joined(separator: "\n")
        if draft.hasPrefix("!") { return .shellMode(draft) }
        if !draft.isEmpty { return .text(draft) }
        return .empty(placeholder: nil)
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

    /// The styled input runs of a boxed OMP row, after removing outer box
    /// borders (`│ ... │`, `╰─ ... ─╯`, `└─ ... ─┘`) and any right-aligned
    /// italic OMP hint on the bottom row.
    private static func ompBoxedLineRuns(_ row: ScreenRow, isBottom: Bool) -> [ScreenRun] {
        var runs = trimBlankRuns(row.runs)
        if isBottom {
            _ = dropLeadingCharacter(matching: { $0 == "╰" || $0 == "└" }, from: &runs)
            _ = dropLeadingCharacter(matching: { $0 == "─" }, from: &runs)
            _ = dropTrailingCharacter(matching: { $0 == "╯" || $0 == "┘" }, from: &runs)
            _ = dropTrailingCharacter(matching: { $0 == "─" }, from: &runs)
            runs = stripOMPRightHint(from: runs)
        } else {
            _ = dropLeadingCharacter(matching: { $0 == "│" }, from: &runs)
            _ = dropTrailingCharacter(matching: { $0 == "│" }, from: &runs)
        }
        return runs
    }

    /// The styled input runs of OMP's unboxed `╰─ ` prompt row, without the
    /// 3-column gutter or a right-aligned italic hint.
    private static func ompPromptRuns(_ row: ScreenRow) -> [ScreenRun] {
        let withoutHint = stripOMPRightHint(from: row.runs)
        return DialogRowScanner.runs(of: ScreenRow(index: row.index, runs: withoutHint), from: 3)
    }

    /// Drops OMP's right-aligned italic hint: before the first message,
    /// U+F0636 U+F0312 `to change thinking effort`, or ⇧⇥ (U+21E7 U+21E5) in
    /// the unicode preset (18.13.3). Only a known hint set apart by at least
    /// two blanks is dropped; anything else stays part of the draft.
    private static func stripOMPRightHint(from sourceRuns: [ScreenRun]) -> [ScreenRun] {
        var runs = sourceRuns
        while let last = runs.last, last.text.allSatisfy(ScreenRow.isBlank) { runs.removeLast() }
        guard let hint = runs.last, hint.style.isItalic,
            let match = hint.text.range(
                of: #"(?:to change thinking effort|to see \d+ running agents?)\s*$"#,
                options: .regularExpression)
        else { return sourceRuns }
        let isRunningAgentsHint = hint.text[match].hasPrefix("to see ")
        runs.removeLast()
        var gap = 0
        var droppedASCIIKey = false
        while let last = runs.popLast() {
            var text = last.text
            while let ch = text.last {
                if ScreenRow.isBlank(ch) {
                    gap += 1
                    text.removeLast()
                } else if ompHintIcons.contains(ch) {
                    gap = 0
                    text.removeLast()
                } else if isRunningAgentsHint, !droppedASCIIKey, text.hasSuffix("Left Left") {
                    droppedASCIIKey = true
                    gap = 0
                    text.removeLast("Left Left".count)
                } else {
                    break
                }
            }
            if !text.isEmpty {
                let width = TerminalCellWidth.width(of: text)
                runs.append(ScreenRun(text: text, style: last.style, column: last.column, width: width))
                break
            }
        }
        return gap >= 2 ? runs : sourceRuns
    }

    private static func trimBlankRuns(_ sourceRuns: [ScreenRun]) -> [ScreenRun] {
        var runs = sourceRuns
        while let first = runs.first, first.text.allSatisfy(ScreenRow.isBlank) { runs.removeFirst() }
        if var first = runs.first {
            var droppedWidth = 0
            var text = first.text
            while let ch = text.first, ScreenRow.isBlank(ch) {
                droppedWidth += TerminalCellWidth.width(of: ch)
                text.removeFirst()
            }
            if droppedWidth > 0 {
                let width = TerminalCellWidth.width(of: text)
                first = ScreenRun(text: text, style: first.style, column: first.column + droppedWidth, width: width)
                runs[0] = first
            }
        }
        while let last = runs.last, last.text.allSatisfy(ScreenRow.isBlank) { runs.removeLast() }
        if var last = runs.last {
            var text = last.text
            while let ch = text.last, ScreenRow.isBlank(ch) { text.removeLast() }
            if text.count != last.text.count {
                let width = TerminalCellWidth.width(of: text)
                last = ScreenRun(text: text, style: last.style, column: last.column, width: width)
                runs[runs.count - 1] = last
            }
        }
        return runs
    }

    private static func dropLeadingCharacter(matching predicate: (Character) -> Bool, from runs: inout [ScreenRun]) -> Bool {
        guard let first = runs.first, let ch = first.text.first, predicate(ch) else { return false }
        let remaining = String(first.text.dropFirst())
        if remaining.isEmpty {
            runs.removeFirst()
        } else {
            let droppedWidth = TerminalCellWidth.width(of: ch)
            let width = TerminalCellWidth.width(of: remaining)
            runs[0] = ScreenRun(text: remaining, style: first.style, column: first.column + droppedWidth, width: width)
        }
        return true
    }

    private static func dropTrailingCharacter(matching predicate: (Character) -> Bool, from runs: inout [ScreenRun]) -> Bool {
        guard let last = runs.last, let ch = last.text.last, predicate(ch) else { return false }
        let remaining = String(last.text.dropLast())
        if remaining.isEmpty {
            runs.removeLast()
        } else {
            let width = TerminalCellWidth.width(of: remaining)
            runs[runs.count - 1] = ScreenRun(text: remaining, style: last.style, column: last.column, width: width)
        }
        return true
    }

    /// Returns the ghost/suggestion text when every visible non-caret run in an
    /// empty OMP composer is painted with OMP's dim ghost style
    /// (`theme.style("dim", ghost)`, or SGR 2 on an unfainted composer).
    /// Typing or pasting replaces ghost text and Enter never submits it, so a
    /// ghost-only box is sendable as `.empty(placeholder:)`.
    /// When the user has typed any prefix (such as `/compact soft ` before
    /// dim `[focus]`), the typed prefix uses the theme's `text` foreground and
    /// fails this check, so the box stays `.text(...)`.
    private static func ompGhostText(
        from runs: [ScreenRun],
        gutterIsDim: Bool,
        bandDimColor: ScreenColor?,
        bandIsLight: Bool?
    ) -> String? {
        var contentRuns: [ScreenRun] = []
        var visibleRuns: [ScreenRun] = []
        for run in runs {
            let trimmed = run.text.trimmingCharacters(in: .whitespaces)
            if trimmed == "▏" { continue }
            if run.style.isReverse, run.text.allSatisfy(ScreenRow.isBlank) { continue }
            contentRuns.append(run)
            if !run.text.allSatisfy(ScreenRow.isBlank) {
                visibleRuns.append(run)
            }
        }
        guard !visibleRuns.isEmpty else { return nil }

        // A terminal may paint a hardware block cursor as a single reverse-video
        // cell over the first character of ghost text.
        let ghostRuns: [ScreenRun]
        if let first = visibleRuns.first, first.style.isReverse, first.text.count == 1, visibleRuns.count >= 2 {
            ghostRuns = Array(visibleRuns.dropFirst())
        } else {
            ghostRuns = visibleRuns
        }

        guard ghostRuns.allSatisfy({
            isOMPGhostRun($0, gutterIsDim: gutterIsDim, bandDimColor: bandDimColor, bandIsLight: bandIsLight)
        }) else {
            return nil
        }
        // Ghost text uses one uniform `dim` foreground color, never a
        // multi-color gradient (such as magic keywords).
        let colored = Set(ghostRuns.compactMap { run -> ScreenColor? in
            (run.style.isDim && !gutterIsDim) ? nil : run.style.foreground
        })
        guard colored.count <= 1 else { return nil }

        let text = contentRuns.map(\.text).joined().trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    private static func isOMPGhostRun(
        _ run: ScreenRun,
        gutterIsDim: Bool,
        bandDimColor: ScreenColor?,
        bandIsLight: Bool?
    ) -> Bool {
        guard !run.style.isBold, !run.style.isItalic, !run.style.isReverse else { return false }
        if run.style.isDim, !gutterIsDim { return true }
        guard let fg = run.style.foreground else { return false }
        return isOMPGhostColor(fg, bandDimColor: bandDimColor, bandIsLight: bandIsLight)
    }

    /// Recognizes OMP's theme `"dim"` foreground color: either an exact match
    /// against the idle `π` segment on the status band (which uses `s: "dim"`
    /// in every theme and color depth), or a muted mid-luminance color outside
    /// every OMP theme's `text` luminance range (dark `text` >= 0.79, light
    /// `text` <= 0.31; all 85 themes' `dim` fall in 0.33...0.73).
    private static func isOMPGhostColor(
        _ color: ScreenColor,
        bandDimColor: ScreenColor?,
        bandIsLight: Bool?
    ) -> Bool {
        if let bandDimColor, color == bandDimColor { return true }
        if case .indexed(let index) = color {
            if index == 8 { return true }
            if index < 16 { return false }
        }
        guard let (r, g, b) = rgbComponents(of: color) else { return false }
        let luma = relativeLuminance(r: r, g: g, b: b)
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let sat = maxC > 0 ? Double(maxC - minC) / Double(maxC) : 0
        guard sat <= 0.45 else { return false }
        switch bandIsLight {
        case true?: return luma >= 0.32 && luma <= 0.55
        case false?: return luma >= 0.35 && luma <= 0.75
        case nil: return luma >= 0.32 && luma <= 0.75
        }
    }

    private static func isOMPGutterDim(_ row: ScreenRow, columnLimit: Int) -> Bool {
        row.runs.first(where: { $0.column < columnLimit && !$0.text.allSatisfy(ScreenRow.isBlank) })?.style.isDim == true
    }

    /// Extracts the theme's `"dim"` foreground color from an idle OMP status
    /// band's `π` / U+F0D57 segment.
    private static func ompBandDimColor(in band: ScreenRow, isWorking: Bool) -> ScreenColor? {
        guard !isWorking else { return nil }
        for run in band.runs {
            let trimmed = run.text.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("π") || trimmed.hasPrefix("\u{F0D57}"),
                !run.style.isBold, !run.style.isItalic, !run.style.isReverse,
                let fg = run.style.foreground
            else { continue }
            switch fg {
            case .rgb(229, 229, 231), .rgb(255, 255, 255), .rgb(0, 0, 0),
                .indexed(0), .indexed(7), .indexed(15):
                return nil
            default:
                return fg
            }
        }
        return nil
    }

    private static func ompBandIsLight(in band: ScreenRow) -> Bool? {
        guard let bg = band.runs.compactMap(\.style.background).first,
            let (r, g, b) = rgbComponents(of: bg)
        else { return nil }
        return relativeLuminance(r: r, g: g, b: b) > 0.5
    }

    private static func rgbComponents(of color: ScreenColor) -> (UInt8, UInt8, UInt8)? {
        switch color {
        case .rgb(let r, let g, let b):
            return (r, g, b)
        case .indexed(let index):
            guard index >= 16 else { return nil }
            if index >= 232 {
                let level = UInt8(8 + Int(index - 232) * 10)
                return (level, level, level)
            }
            let cube: [UInt8] = [0, 95, 135, 175, 215, 255]
            let n = Int(index) - 16
            return (cube[n / 36], cube[(n / 6) % 6], cube[n % 6])
        }
    }

    private static func relativeLuminance(r: UInt8, g: UInt8, b: UInt8) -> Double {
        (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) / 255.0
    }

    private static let ompHintIcons: Set<Character> = ["\u{F0636}", "\u{F0312}", "\u{21E7}", "\u{21E5}", "\u{2190}"]

    /// Recognizes OMP's second statusline row drawn inside a boxed composer
    /// directly below the top status border (e.g.
    /// `🎯 Goal 4.5M · $0.40 (+3.72) · 🎮 GTA6: Find GTA6 PC projects and ROM`).
    private static func isOMPStatusSubRow(_ text: String) -> Bool {
        guard text.contains(" · ") else { return false }
        let prefixes = ["🎯", "\u{F140}", "🎮", "Goal ", "$"]
        if prefixes.contains(where: { text.hasPrefix($0) }) { return true }
        return text.range(of: #"\$\d+\.\d{2}"#, options: .regularExpression) != nil
    }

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
