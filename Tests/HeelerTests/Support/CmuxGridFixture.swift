import Foundation

@testable import Heeler

/// What a terminal that painted `grid` must hold, built from the grid alone.
struct CmuxVTExpectation {
    typealias Cell = CmuxVTModel.Cell

    var screen: [[Cell]]
    var history: [[Cell]]
    var columns: Int
    var rows: Int
    var cursor: CmuxGrid.Cursor?
    var modes: [CmuxGrid.Mode]
    var isAlternate: Bool
    var theme: CmuxGrid.Theme?
    var issues: [String] = []

    private static let screenModes: Set<Int> = [47, 1047, 1048, 1049]

    init(_ grid: CmuxGrid) {
        columns = grid.columns
        rows = grid.rows
        cursor = grid.cursor
        modes = grid.modes.filter { $0.ansi || !Self.screenModes.contains($0.code) }
        for known in CmuxGridGenerator.modeCodes where !modes.contains(where: { $0.code == known.code && $0.ansi == known.ansi }) {
            modes.append(.init(code: known.code, ansi: known.ansi, on: CmuxVTModel.defaultMode(code: known.code, ansi: known.ansi)))
        }
        isAlternate = grid.activeScreen == .alternate
        theme = grid.theme
        screen = Self.rows(grid.rowSpans, count: grid.rows, columns: grid.columns, issues: &issues)
        history = Self.rows(grid.scrollbackSpans, count: grid.scrollbackRows, columns: grid.columns, issues: &issues)
    }

    private static func rows(_ spans: [CmuxGrid.Span], count: Int, columns: Int, issues: inout [String]) -> [[Cell]] {
        var lines = Array(repeating: Array(repeating: Cell(), count: columns), count: count)
        for span in spans.sorted(by: { ($0.row, $0.column) < ($1.row, $1.column) }) {
            guard lines.indices.contains(span.row) else {
                issues.append("span row \(span.row) outside \(count) rows")
                continue
            }
            var column = span.column
            for character in span.text {
                let width = CmuxVTModel.width(of: character)
                if width == 0 {
                    attach(character, to: &lines[span.row], before: column)
                    continue
                }
                guard column + width <= columns else {
                    issues.append("span at \(span.row),\(span.column) overruns \(columns) columns")
                    break
                }
                lines[span.row][column] = Cell(text: String(character), width: width, isSpacer: false, style: span.style)
                if width == 2 {
                    lines[span.row][column + 1] = Cell(text: "", width: 1, isSpacer: true, style: span.style)
                }
                column += width
            }
            if let declared = span.cellWidth, declared != column - span.column {
                issues.append("span \(span.text.debugDescription) declares \(declared) cells, holds \(column - span.column)")
            }
        }
        return lines
    }

    private static func attach(_ mark: Character, to line: inout [Cell], before column: Int) {
        var index = column - 1
        guard index >= 0 else { return }
        if line[index].isSpacer { index -= 1 }
        guard index >= 0 else { return }
        line[index].text.append(mark)
    }
}

extension CmuxVTModel {
    /// Each way the model's state differs from `expectation`; empty when they
    /// match. `historyCount` pins the total history length when it is known.
    func differences(from expectation: CmuxVTExpectation, historyCount: Int? = nil) -> [String] {
        var found = expectation.issues
        if isAlternate != expectation.isAlternate {
            found.append("alternate screen is \(isAlternate), expected \(expectation.isAlternate)")
        }
        if columns != expectation.columns || rows != expectation.rows {
            found.append("size \(columns)x\(rows), expected \(expectation.columns)x\(expectation.rows)")
            return found
        }
        found += screenDifferences(expectation.screen, label: "screen")
        found += historyDifferences(expectation.history, historyCount: historyCount)
        found += cursorDifferences(expectation.cursor)
        for mode in expectation.modes where self.mode(mode.code, ansi: mode.ansi) != mode.on {
            found.append("mode \(mode.ansi ? "" : "?")\(mode.code) is \(!mode.on), expected \(mode.on)")
        }
        found += themeDifferences(expectation.theme)
        return found
    }

    private func screenDifferences(_ expected: [[Cell]], label: String) -> [String] {
        var found: [String] = []
        for (row, line) in screen.enumerated() {
            for (column, cell) in line.enumerated() where cell != expected[row][column] {
                found.append("\(label) \(row),\(column): \(describe(cell)), expected \(describe(expected[row][column]))")
                if found.count >= 6 { return found }
            }
        }
        return found
    }

    private func historyDifferences(_ expected: [[Cell]], historyCount: Int?) -> [String] {
        var found: [String] = []
        if let historyCount, history.count != historyCount {
            found.append("history holds \(history.count) lines, expected \(historyCount)")
        }
        guard history.count >= expected.count else {
            found.append("history holds \(history.count) lines, grid scrollback has \(expected.count)")
            return found
        }
        let held = history.suffix(expected.count)
        for (offset, (line, want)) in zip(held, expected).enumerated() where line != want {
            found.append("history line \(offset) differs: \(text(line)) vs \(text(want))")
            break
        }
        return found
    }

    private func cursorDifferences(_ expected: CmuxGrid.Cursor?) -> [String] {
        guard let expected else {
            return cursor.visible ? ["cursor visible, grid has none"] : []
        }
        var found: [String] = []
        if cursor.visible != expected.visible { found.append("cursor visible \(cursor.visible), expected \(expected.visible)") }
        if (cursor.row, cursor.column) != (expected.row, expected.column) {
            found.append("cursor at \(cursor.row),\(cursor.column), expected \(expected.row),\(expected.column)")
        }
        let shape: CmuxGrid.Cursor.Shape = expected.shape == .blockHollow ? .block : expected.shape
        if cursor.shape != shape || cursor.blinking != expected.blinking {
            found.append("cursor \(cursor.shape) blinking \(cursor.blinking), expected \(shape) blinking \(expected.blinking)")
        }
        return found
    }

    private func themeDifferences(_ expected: CmuxGrid.Theme?) -> [String] {
        guard let expected else { return [] }
        var found: [String] = []
        if let color = expected.foreground, foreground != color { found.append("foreground \(String(describing: foreground)), expected \(color)") }
        if let color = expected.background, background != color { found.append("background \(String(describing: background)), expected \(color)") }
        if let color = expected.cursor, cursorColor != color { found.append("cursor color \(String(describing: cursorColor)), expected \(color)") }
        for (index, color) in expected.palette.enumerated() where paletteColor(index) != color {
            found.append("palette \(index) is \(paletteColor(index)), expected \(color)")
            break
        }
        return found
    }

    private func describe(_ cell: Cell) -> String {
        "\(cell.text.debugDescription) w\(cell.width)\(cell.isSpacer ? " spacer" : "") \(cell.style)"
    }

    private func text(_ line: [Cell]) -> String {
        line.map { $0.isSpacer ? "" : ($0.text.isEmpty ? " " : $0.text) }.joined().debugDescription
    }
}

/// Fixtures under `Tests/HeelerTests/Fixtures/`, read from the source tree.
enum CmuxGridFixture {
    static func data(_ name: String) throws -> Data {
        if let bundled = Bundle(for: Locator.self).url(forResource: name, withExtension: nil) {
            return try Data(contentsOf: bundled)
        }
        let directory = URL(filePath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures", directoryHint: .isDirectory)
        return try Data(contentsOf: directory.appending(path: name))
    }

    private final class Locator {}

    /// The grids of a fixture file: a JSON array of `mobile.terminal.replay`
    /// results, in capture order.
    static func grids(_ name: String) throws -> [CmuxGrid] {
        let results = try JSONDecoder().decode([CmuxReplayResult].self, from: data(name))
        return results.compactMap(\.renderGrid)
    }

    /// The frames of `cmux-grid-synthetic.json`, each with the case it covers.
    static func synthetic() throws -> [(name: String, grid: CmuxGrid)] {
        try named("cmux-grid-synthetic.json")
    }

    /// Four replays from a cmux 0.65.2 DEV app: scrollback (viewport anchor, a
    /// 240-line window of 354), scrollback-screen (screen anchor, all 354),
    /// alternate, and wide (CJK, ZWJ emoji and a combining mark, two lines on).
    static func dev() throws -> [(name: String, grid: CmuxGrid)] {
        try named("cmux-grid-dev.json")
    }

    private static func named(_ file: String) throws -> [(name: String, grid: CmuxGrid)] {
        struct Entry: Decodable {
            var name: String
            var result: CmuxReplayResult

            init(from decoder: any Decoder) throws {
                name = try decoder.container(keyedBy: Keys.self).decode(String.self, forKey: .name)
                result = try CmuxReplayResult(from: decoder)
            }

            private enum Keys: String, CodingKey { case name }
        }
        return try JSONDecoder().decode([Entry].self, from: data(file))
            .compactMap { entry in entry.result.renderGrid.map { (entry.name, $0) } }
    }
}

/// SplitMix64, so a failing sequence replays from its seed.
struct CmuxGridRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// Random grids and the steps a terminal takes between two captures.
struct CmuxGridGenerator {
    var random: CmuxGridRandom
    var columns: Int
    var rows: Int
    var scrollbackLimit: Int?
    var alternateKeepsScrollback = false
    /// Rows come from a pool of two, one of them blank, so history repeats.
    var repeatedLines = false
    /// Modes at their reset value are left out of the frame, as a producer
    /// that lists only what differs would.
    var omitsDefaultModes = false
    private(set) var pushedInAll: UInt64 = 0

    private(set) var primaryRows: [[CmuxGrid.Span]] = []
    private(set) var scrollback: [[CmuxGrid.Span]] = []
    private(set) var cursor: CmuxGrid.Cursor?
    private(set) var modes: [CmuxGrid.Mode]
    private(set) var theme: CmuxGrid.Theme?
    private(set) var isAlternate = false
    private(set) var alternateRows: [[CmuxGrid.Span]] = []

    static let tokens: [(text: String, weight: Int)] = [
        ("hello", 6), ("world ", 6), ("x", 4), ("  ", 2), ("0123456789", 2),
        ("中文字", 2), ("ｗｉｄｅ", 1), ("한글", 1),
        ("e\u{301}", 2), ("a\u{308}\u{323}", 1),
        ("😀", 2), ("👨‍👩‍👧", 1), ("❤️", 1), ("🇺🇸", 1), ("👍🏽", 1), ("✌🏻", 1), ("⚡\u{FE0E}", 1),
        ("\u{E0B0}", 2), ("\u{F0035}", 1),
        ("─┼─", 1), ("‹›", 1),
    ]

    static let styles: [CmuxGrid.Style] = [
        .default,
        .init(flags: [.bold]),
        .init(foreground: .palette(3)),
        .init(foreground: .rgb(.init(243, 139, 168)), background: .rgb(.init(17, 17, 27))),
        .init(background: .palette(4), flags: [.inverse, .underline]),
        .init(foreground: .palette(200), flags: [.faint, .italic, .strikethrough]),
        .init(flags: [.invisible, .blink, .overline]),
        .init(foreground: .rgb(.init(0, 255, 0)), flags: [.bold, .underline]),
    ]

    static let modeCodes: [(code: Int, ansi: Bool)] = [
        (2, true), (4, true), (12, true), (20, true), (1, false), (5, false), (6, false), (7, false), (8, false),
        (9, false), (45, false), (66, false), (1000, false), (1002, false), (1003, false), (1004, false),
        (1005, false), (1006, false), (1015, false), (1007, false), (2004, false), (2027, false),
    ]

    init(seed: UInt64, columns: Int, rows: Int) {
        random = CmuxGridRandom(seed: seed)
        self.columns = columns
        self.rows = rows
        modes = Self.modeCodes.map { .init(code: $0.code, ansi: $0.ansi, on: Self.defaultOn($0)) }
        primaryRows = (0..<rows).map { _ in Self.emptyRow }
        alternateRows = primaryRows
    }

    private static let emptyRow: [CmuxGrid.Span] = []

    private static func defaultOn(_ mode: (code: Int, ansi: Bool)) -> Bool {
        CmuxVTModel.defaultMode(code: mode.code, ansi: mode.ansi)
    }

    var grid: CmuxGrid {
        let visible = isAlternate ? alternateRows : primaryRows
        let history = isAlternate && !alternateKeepsScrollback ? [] : scrollback
        return CmuxGrid(
            surfaceID: "11111111-2222-3333-4444-555555555555", renderEpoch: "epoch-1",
            columns: columns, rows: rows, isFull: true,
            activeScreen: isAlternate ? .alternate : .primary, cursor: cursor,
            modes: modes.filter { !(omitsDefaultModes && $0.on == CmuxVTModel.defaultMode(code: $0.code, ansi: $0.ansi)) },
            rowSpans: flatten(visible), scrollbackSpans: flatten(history), scrollbackRows: history.count, theme: theme,
            historyRows: pushedInAll, rowSpaceRevision: 1)
    }

    private func flatten(_ lines: [[CmuxGrid.Span]]) -> [CmuxGrid.Span] {
        lines.enumerated().flatMap { row, spans in spans.map { span -> CmuxGrid.Span in
            var placed = span
            placed.row = row
            return placed
        } }
    }

    // MARK: Randomness

    mutating func int(_ range: Range<Int>) -> Int { Int.random(in: range, using: &random) }
    mutating func chance(_ percent: Int) -> Bool { int(0..<100) < percent }

    private mutating func token() -> String {
        let total = Self.tokens.reduce(0) { $0 + $1.weight }
        var pick = int(0..<total)
        for entry in Self.tokens {
            if pick < entry.weight { return entry.text }
            pick -= entry.weight
        }
        return "x"
    }

    mutating func randomRow() -> [CmuxGrid.Span] {
        if repeatedLines {
            return chance(50) ? [] : [.init(row: 0, column: 0, text: "same", cellWidth: 4)]
        }
        guard chance(85) else { return [] }
        var spans: [CmuxGrid.Span] = []
        var column = chance(30) ? int(0..<max(1, columns / 4)) : 0
        while column < columns, chance(80) {
            var text = ""
            var width = 0
            for _ in 0..<int(1..<4) {
                let piece = token()
                let pieceWidth = piece.reduce(0) { $0 + CmuxVTModel.width(of: $1) }
                guard column + width + pieceWidth <= columns else { break }
                text += piece
                width += pieceWidth
            }
            guard width > 0 else { break }
            let style = Self.styles[int(0..<Self.styles.count)]
            spans.append(.init(row: 0, column: column, text: text, cellWidth: width, style: style))
            column += width + (chance(40) ? int(1..<4) : 0)
        }
        return spans
    }

    mutating func randomizeAll() {
        primaryRows = (0..<rows).map { _ in randomRow() }
        scrollback = (0..<int(0..<(rows + 3))).map { _ in randomRow() }
        cursor = randomCursor()
        theme = randomTheme()
    }

    private mutating func randomCursor() -> CmuxGrid.Cursor? {
        guard chance(95) else { return nil }
        let shapes: [CmuxGrid.Cursor.Shape] = [.block, .bar, .underline, .blockHollow]
        return .init(
            row: int(0..<rows), column: int(0..<columns), visible: chance(85),
            shape: shapes[int(0..<shapes.count)], blinking: chance(50))
    }

    private mutating func randomTheme() -> CmuxGrid.Theme? {
        guard chance(70) else { return nil }
        func color() -> CmuxGrid.RGB { .init(UInt8(int(0..<256)), UInt8(int(0..<256)), UInt8(int(0..<256))) }
        let count = chance(50) ? 16 : 256
        let palette = (0..<count).map { index -> CmuxGrid.RGB in
            index >= 16 && chance(90) ? Self.standardPalette(index) : color()
        }
        return .init(
            foreground: chance(85) ? color() : nil, background: chance(85) ? color() : nil,
            cursor: chance(75) ? color() : nil, palette: palette)
    }

    static func standardPalette(_ index: Int) -> CmuxGrid.RGB {
        if index >= 232 {
            let level = UInt8(8 + 10 * (index - 232))
            return .init(level, level, level)
        }
        let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
        let cube = index - 16
        return .init(levels[cube / 36], levels[cube / 6 % 6], levels[cube % 6])
    }

    // MARK: Steps between captures

    enum Step: CaseIterable {
        case editRows, moveCursor, toggleMode, scroll, toggleAlternate, changeTheme, nothing
    }

    mutating func apply(_ step: Step) {
        switch step {
        case .editRows: editRows()
        case .moveCursor: cursor = randomCursor()
        case .toggleMode: toggleMode()
        case .scroll: scroll(by: int(1..<(rows + 4)))
        case .toggleAlternate: toggleAlternate()
        case .changeTheme: theme = randomTheme()
        case .nothing: break
        }
    }

    private mutating func editRows() {
        for _ in 0..<int(1..<4) {
            let row = int(0..<rows)
            let fresh = randomRow()
            if isAlternate { alternateRows[row] = fresh } else { primaryRows[row] = fresh }
        }
    }

    private static let mouseGroups: [Set<Int>] = [[9, 1000, 1002, 1003], [1005, 1006, 1015, 1016]]

    /// A mouse event or format mode turning on turns its group's others off:
    /// a terminal holds one of each.
    private mutating func toggleMode() {
        let index = int(0..<modes.count)
        modes[index].on.toggle()
        let changed = modes[index]
        guard changed.on, !changed.ansi, let group = Self.mouseGroups.first(where: { $0.contains(changed.code) })
        else { return }
        for other in modes.indices where other != index && !modes[other].ansi && group.contains(modes[other].code) {
            modes[other].on = false
        }
    }

    private mutating func scroll(by count: Int) {
        guard !isAlternate else {
            editRows()
            return
        }
        for _ in 0..<count {
            pushedInAll += 1
            scrollback.append(primaryRows.removeFirst())
            primaryRows.append(randomRow())
            if let scrollbackLimit, scrollback.count > scrollbackLimit { scrollback.removeFirst() }
        }
    }

    private mutating func toggleAlternate() {
        isAlternate.toggle()
        if isAlternate { alternateRows = (0..<rows).map { _ in randomRow() } }
        cursor = randomCursor()
    }
}

extension CmuxGrid {
    /// What a terminal of `columns` by `rows` cells must show of this grid:
    /// the right edge cut at cluster boundaries, the bottom rows kept (moved up
    /// only to hold the cursor), the rest of a larger terminal blank. Written
    /// from the rule, with the model's widths.
    func clipped(columns: Int, rows: Int) -> CmuxGrid {
        var result = self
        let first = rows >= self.rows ? 0 : min(self.rows - rows, max(0, cursor?.row ?? self.rows))
        result.columns = columns
        result.rows = rows
        result.rowSpans = rowSpans.compactMap { span in
            guard (first..<(first + rows)).contains(span.row) else { return nil }
            var moved = span
            moved.row -= first
            return Self.cut(moved, to: columns)
        }
        result.scrollbackSpans = scrollbackSpans.compactMap { Self.cut($0, to: columns) }
        result.cursor = cursor.map {
            .init(row: $0.row - first, column: min($0.column, columns - 1), visible: $0.visible, shape: $0.shape, blinking: $0.blinking)
        }
        return result
    }

    private static func cut(_ span: Span, to columns: Int) -> Span? {
        guard span.column < columns else { return nil }
        var kept = ""
        var edge = span.column
        for cluster in span.text {
            let width = CmuxVTModel.width(of: cluster)
            guard edge + width <= columns else { break }
            kept.append(cluster)
            edge += width
        }
        guard !kept.isEmpty else { return nil }
        var cut = span
        cut.text = kept
        cut.cellWidth = edge - span.column
        return cut
    }
}
