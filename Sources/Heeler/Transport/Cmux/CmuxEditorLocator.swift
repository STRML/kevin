import Foundation

/// Where a program's line editor sits on a cmux screen, for the predicted echo. A locator names an
/// editor only where the app can positively identify one, with a caret it can read: anything else
/// is not guessed.
enum CmuxEditorLocator {
    /// Typed into an empty Claude Code or agy box these open a command list, a file picker or shell mode.
    private static let claudeOpeners: Set<Character> = ["/", "@", "!"]
    private static let agyOpeners: Set<Character> = ["/", "@", "!"]
    /// The columns of the prompt marker and the space after it.
    private static let claudeFieldStart = 2
    private static let agyFieldStart = 2

    static func locator(for program: ChatProgram) -> PredictionEngine.Locator? {
        switch program {
        case .claude: claude
        case .agy: agy
        default: nil
        }
    }

    /// Claude Code's box: one input row between two rules, a `❯` and a space, then the draft. The
    /// caret is a reversed cell (the terminal cursor stays hidden), the same cell the detector reads.
    /// A draft that wraps, a popup, a dialog, shell mode or a box with no caret on screen is nil.
    static func claude(_ grid: CmuxGrid) -> PredictionEditor? {
        let screen = grid.chatScreen
        let isEmpty: Bool
        switch InputBoxStateDetector.detect(screen, program: .claude) {
        case .empty: isEmpty = true
        case .text: isEmpty = false
        default: return nil
        }
        guard let box = ClaudeInputBox.locate(in: screen), box.glyph == "❯", box.inputRows.count == 1 else { return nil }
        return locateSingleRow(
            in: grid, row: box.inputRows.lowerBound, fieldStart: claudeFieldStart,
            isEmpty: isEmpty, opens: claudeOpeners)
    }

    /// Antigravity CLI's box: one input row between two rules, a `>` and a space, then the draft.
    /// agy leaves the terminal's hardware cursor visible on the input row (or an inverse caret cell
    /// if a theme draws one). A wrapped draft, bash mode, popup, dialog, swarm board, pending
    /// double-press, blocking footer or exited screen is nil.
    static func agy(_ grid: CmuxGrid) -> PredictionEditor? {
        let screen = grid.chatScreen
        let row: Int
        let isEmpty: Bool
        switch InputBoxStateDetector.detect(screen, program: .agy) {
        case .empty:
            guard let box = AgyScreen(screen).composer,
                  box.mode == .prompt,
                  box.bottomRule == box.topRule + 2
            else { return nil }
            row = box.topRule + 1
            isEmpty = true
        case .text:
            guard let box = AgyScreen(screen).composer,
                  box.mode == .prompt,
                  box.bottomRule == box.topRule + 2
            else { return nil }
            row = box.topRule + 1
            isEmpty = false
        case .unknown:
            guard let fallback = agyCursorAnchoredRow(in: grid, screen: screen) else { return nil }
            row = fallback.row
            isEmpty = fallback.isEmpty
        default:
            return nil
        }
        return locateSingleRow(
            in: grid, row: row, fieldStart: agyFieldStart, isEmpty: isEmpty, opens: agyOpeners)
    }

    /// Fallback for newer agy builds (e.g. 1.6.0) whose bottom rule embeds an inline badge such as
    /// `ctx XX%`, when `grid.cursor` sits visibly on a single-row `> ` prompt between two rules.
    private static func agyCursorAnchoredRow(
        in grid: CmuxGrid, screen: ANSIScreen
    ) -> (row: Int, isEmpty: Bool)? {
        let agy = AgyScreen(screen)
        guard !agy.hasExited, agy.composer == nil, agy.below == nil,
              !agy.showsDialog, !agy.showsSwarmBoard,
              let cursor = grid.cursor, cursor.visible,
              cursor.row > 0, cursor.row + 1 < grid.rows,
              cursor.column >= agyFieldStart,
              cursor.row < screen.rows.count, cursor.row + 1 < screen.rows.count
        else { return nil }

        let ruleWidth = max(1, screen.columns)
        guard isRuleRow(screen.rows[cursor.row - 1].trimmedText, width: ruleWidth, allowEmbeddedLabel: false),
              isRuleRow(screen.rows[cursor.row + 1].trimmedText, width: ruleWidth, allowEmbeddedLabel: true)
        else { return nil }

        // Reject if an overlay/popup menu sits below the bottom rule.
        let footerLines = screen.rows[(cursor.row + 2)...]
            .map(\.trimmedText)
            .filter { !$0.isEmpty }
        guard footerLines.count <= 2,
              !footerLines.contains(where: { $0.hasPrefix("/") || $0.hasPrefix("❯") })
        else { return nil }

        // Require the `> ` prompt prefix at columns 0..1 (never `! ` bash mode).
        var prefix: [Int: Character] = [:]
        var hasTypedText = false
        for span in grid.rowSpans where span.row == cursor.row {
            let width = span.cellWidth ?? span.text.reduce(0) { $0 + CmuxCellWidth.of($1) }
            guard width == span.text.count else { return nil }
            for (offset, ch) in span.text.enumerated() {
                let col = span.column + offset
                if col < agyFieldStart {
                    prefix[col] = ch
                } else if !ch.isWhitespace {
                    let isPlaceholder = cursor.column == agyFieldStart && span.style.flags.contains(.faint)
                    if !isPlaceholder {
                        hasTypedText = true
                    }
                }
            }
        }
        guard prefix[0] == ">", prefix[1] == nil || prefix[1] == " " || prefix[1] == "\u{00A0}" else {
            return nil
        }
        return (row: cursor.row, isEmpty: !hasTypedText)
    }

    private static func isRuleRow(_ text: String, width: Int, allowEmbeddedLabel: Bool) -> Bool {
        guard !text.isEmpty,
              let first = text.first, first == "─" || first == "━",
              let last = text.last, last == "─" || last == "━"
        else { return false }
        let ruleCount = text.filter { $0 == "─" || $0 == "━" }.count
        if !allowEmbeddedLabel {
            return ruleCount == text.count && text.count >= max(8, width - 2)
        }
        return text.count >= max(8, width - 2) && ruleCount * 2 >= text.count
    }

    private static func locateSingleRow(
        in grid: CmuxGrid, row: Int, fieldStart: Int, isEmpty: Bool, opens: Set<Character>
    ) -> PredictionEditor? {
        var cells: [Int: (character: Character, isInverse: Bool)] = [:]
        for span in grid.rowSpans where span.row == row {
            let width = span.cellWidth ?? span.text.reduce(0) { $0 + CmuxCellWidth.of($1) }
            guard width == span.text.count else { return nil }
            for (offset, character) in span.text.enumerated() where span.column + offset >= fieldStart {
                cells[span.column + offset] = (character, span.style.flags.contains(.inverse))
            }
        }
        let inverse = cells.filter(\.value.isInverse).keys
        guard inverse.count <= 1 else { return nil }
        let drawn = cells.filter { !$0.value.character.isWhitespace }.keys
        let end = max((drawn.max() ?? fieldStart - 1) + 1, fieldStart)
        let caret: Int
        let caretIsInverseCell: Bool
        if let column = inverse.first {
            caret = column
            caretIsInverseCell = true
        } else if let cursor = grid.cursor, cursor.visible, cursor.row == row {
            caret = cursor.column
            caretIsInverseCell = false
        } else {
            return nil
        }
        guard caret >= fieldStart, !isEmpty || caret == fieldStart else { return nil }
        return PredictionEditor(
            row: row, start: fieldStart, end: end, clearEnd: caretIsInverseCell ? max(end, caret + 1) : end,
            caret: caret, isEmpty: isEmpty, caretIsInverseCell: caretIsInverseCell, opens: opens)
    }
}
