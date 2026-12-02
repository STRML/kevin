import Foundation

/// A key the viewer pressed, as the prediction engine reads it.
enum PredictedKey: Equatable, Sendable {
    /// One printable character that takes one cell.
    case character(Character)
    case backspace
    case left
    case right
    /// Return: ends the line and lifts a pause the kill streak put on guessing.
    case submit
    /// Anything the engine does not draw: Tab, Escape, a control byte, Up, Down, a function key,
    /// a paste, a wide or combining character. It ends the run of guesses before it.
    case other

    /// The key for one character the view typed.
    init(typed character: Character) {
        let scalars = character.unicodeScalars
        guard scalars.count == 1, let scalar = scalars.first, CmuxCellWidth.of(character) == 1 else {
            self = .other
            return
        }
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator, .format, .surrogate, .privateUse, .unassigned:
            self = .other
        default:
            self = .character(character)
        }
    }
}

/// Where a program's line editor sits on a screen, as far as one guess needs it.
struct PredictionEditor: Equatable, Sendable {
    var row: Int
    /// The first column the user's text can occupy, after the prompt marker.
    var start: Int
    /// One past the last non-blank cell of the draft, or of the placeholder when the box is empty.
    var end: Int
    /// One past the last cell the editor drew on the row, which a guess redraws: `end`, and a
    /// caret the program draws as an inverse cell after it.
    var clearEnd: Int
    /// The caret's column.
    var caret: Int
    /// Whether `end` bounds a placeholder. The first guess blanks it.
    var isEmpty: Bool
    /// The program draws its caret as an inverse cell, where the terminal's cursor stays elsewhere.
    var caretIsInverseCell = false
    /// Characters that, typed into an empty box, open a popup or another mode.
    var opens: Set<Character> = []
}

/// The cells of one editor row, from its first editable column, with the caret.
struct PredictionLine: Equatable, Sendable {
    struct Cell: Equatable, Sendable {
        var character: Character
        var style: CmuxGrid.Style
        var isGuess = false
    }

    /// What a line's text and caret say, for telling whether a screen shows an edit.
    struct State: Equatable, Sendable {
        var text: String
        var caret: Int
    }

    enum Outcome: Equatable, Sendable {
        case changed
        /// Nothing to do, as Backspace at the start of the line.
        case unchanged
        /// The edit cannot be drawn: it reaches the right edge.
        case refused
    }

    private(set) var start: Int
    private let columns: Int
    private(set) var cells: [Cell]
    private(set) var caret: Int

    var state: State {
        var text = String(cells.map(\.character))
        while text.last == " " { text.removeLast() }
        return State(text: text, caret: caret)
    }

    /// Nil when a cell of the line is wider than one column: its columns do not count by characters.
    init?(_ grid: CmuxGrid, _ editor: PredictionEditor) {
        guard editor.start >= 0, editor.start <= editor.end, editor.end <= grid.columns,
              editor.caret >= editor.start, editor.caret < grid.columns else { return nil }
        start = editor.start
        columns = grid.columns
        // An empty box shows a placeholder, which is not text: the line starts empty.
        let width = editor.isEmpty ? 0 : editor.end - editor.start
        var cells = [Cell](repeating: Cell(character: " ", style: .default), count: width)
        for span in grid.rowSpans where span.row == editor.row && !editor.isEmpty {
            let width = span.cellWidth ?? span.text.reduce(0) { $0 + CmuxCellWidth.of($1) }
            let reaches = span.column < editor.end && span.column + width > editor.start
            guard !reaches || width == span.text.count else { return nil }
            for (offset, character) in span.text.enumerated() {
                let column = span.column + offset
                guard column >= editor.start, column < editor.end else { continue }
                cells[column - editor.start] = Cell(character: character, style: span.style)
            }
        }
        let padding = max(editor.caret - editor.start - cells.count, 0)
        cells += [Cell](repeating: Cell(character: " ", style: .default), count: padding)
        self.cells = cells
        caret = editor.caret
    }

    mutating func apply(_ key: PredictedKey) -> Outcome {
        let index = caret - start
        switch key {
        case .character(let character):
            // No wrap, and a shifted tail may not come within three of the right edge.
            guard start + cells.count + 1 < columns else { return .refused }
            if index < cells.count, start + cells.count + 1 > columns - 3 { return .refused }
            cells.insert(Cell(character: character, style: glyphStyle(at: index), isGuess: true), at: index)
            caret += 1
            return .changed
        case .backspace:
            guard index > 0 else { return .unchanged }
            cells.remove(at: index - 1)
            caret -= 1
            return .changed
        case .left:
            guard index > 0 else { return .unchanged }
            caret -= 1
            return .changed
        case .right:
            guard index < cells.count else { return .unchanged }
            caret += 1
            return .changed
        case .submit, .other:
            return .refused
        }
    }

    /// A guessed glyph takes its neighbour's colors and nothing else, so it reads as typed text.
    private func glyphStyle(at index: Int) -> CmuxGrid.Style {
        let neighbour = index > 0 ? cells[index - 1] : cells.first
        guard let style = neighbour?.style else { return .default }
        return CmuxGrid.Style(foreground: style.foreground, background: style.background)
    }

    /// `grid` with this line in the editor's row. Guessed glyphs are underlined, and the cursor
    /// (or the inverse cell the program draws as its caret) sits at the caret.
    func written(into grid: CmuxGrid, editor: PredictionEditor) -> CmuxGrid {
        var grid = grid
        var drawn = cells
        if editor.caretIsInverseCell {
            for index in drawn.indices { drawn[index].style.flags.remove(.inverse) }
            let caretIndex = caret - start
            if caretIndex < drawn.count {
                drawn[caretIndex].style.flags.insert(.inverse)
            } else {
                var blank = Cell(character: " ", style: .default)
                blank.style.flags.insert(.inverse)
                drawn.append(blank)
            }
        }
        grid.rowSpans = grid.rowSpans.flatMap { Self.outside(of: start..<max(editor.clearEnd, start + drawn.count), on: editor.row, span: $0) }
        grid.rowSpans += spans(of: drawn, row: editor.row)
        if !editor.caretIsInverseCell, var cursor = grid.cursor {
            cursor.row = editor.row
            cursor.column = caret
            grid.cursor = cursor
        }
        return grid
    }

    /// The part of `span` that lies outside `columns` on `row`, as zero, one or two spans.
    private static func outside(of columns: Range<Int>, on row: Int, span: CmuxGrid.Span) -> [CmuxGrid.Span] {
        guard span.row == row else { return [span] }
        let width = span.cellWidth ?? span.text.reduce(0) { $0 + CmuxCellWidth.of($1) }
        let end = span.column + width
        guard span.column < columns.upperBound, end > columns.lowerBound else { return [span] }
        guard width == span.text.count else { return [] }
        var kept: [CmuxGrid.Span] = []
        let characters = Array(span.text)
        if span.column < columns.lowerBound {
            let before = String(characters[..<(columns.lowerBound - span.column)])
            kept.append(CmuxGrid.Span(
                row: row, column: span.column, text: before, cellWidth: before.count, style: span.style))
        }
        if end > columns.upperBound {
            let after = String(characters[(columns.upperBound - span.column)...])
            kept.append(CmuxGrid.Span(
                row: row, column: columns.upperBound, text: after, cellWidth: after.count, style: span.style))
        }
        return kept
    }

    private func spans(of cells: [Cell], row: Int) -> [CmuxGrid.Span] {
        var spans: [CmuxGrid.Span] = []
        var run: (column: Int, text: String, style: CmuxGrid.Style)?
        func close() {
            guard let finished = run else { return }
            spans.append(CmuxGrid.Span(
                row: row, column: finished.column, text: finished.text, cellWidth: finished.text.count,
                style: finished.style))
            run = nil
        }
        for (offset, cell) in cells.enumerated() {
            var style = cell.style
            if cell.isGuess, cell.character != " " { style.flags.insert(.underline) }
            if cell.character == " ", style == .default {
                close()
                continue
            }
            if var current = run, current.style == style {
                current.text.append(cell.character)
                run = current
            } else {
                close()
                run = (start + offset, String(cell.character), style)
            }
        }
        close()
        return spans
    }
}
