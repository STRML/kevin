import Foundation

/// Where a program's line editor sits on a cmux screen, for the predicted echo. A locator names an
/// editor only where the app can positively identify one, with a caret it can read: anything else
/// is not guessed.
enum CmuxEditorLocator {
    /// Typed into an empty Claude Code box these open a command list, a file picker or shell mode.
    private static let claudeOpeners: Set<Character> = ["/", "@", "!"]
    /// The columns of the prompt marker and the space after it.
    private static let claudeFieldStart = 2

    static func locator(for program: ChatProgram) -> PredictionEngine.Locator? {
        switch program {
        case .claude: claude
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
        let row = box.inputRows.lowerBound
        var cells: [Int: (character: Character, isInverse: Bool)] = [:]
        for span in grid.rowSpans where span.row == row {
            let width = span.cellWidth ?? span.text.reduce(0) { $0 + CmuxCellWidth.of($1) }
            guard width == span.text.count else { return nil }
            for (offset, character) in span.text.enumerated() where span.column + offset >= claudeFieldStart {
                cells[span.column + offset] = (character, span.style.flags.contains(.inverse))
            }
        }
        let inverse = cells.filter(\.value.isInverse).keys
        guard inverse.count <= 1 else { return nil }
        let drawn = cells.filter { !$0.value.character.isWhitespace }.keys
        let end = max((drawn.max() ?? claudeFieldStart - 1) + 1, claudeFieldStart)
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
        guard caret >= claudeFieldStart, !isEmpty || caret == claudeFieldStart else { return nil }
        return PredictionEditor(
            row: row, start: claudeFieldStart, end: end, clearEnd: caretIsInverseCell ? max(end, caret + 1) : end,
            caret: caret, isEmpty: isEmpty, caretIsInverseCell: caretIsInverseCell, opens: claudeOpeners)
    }
}
