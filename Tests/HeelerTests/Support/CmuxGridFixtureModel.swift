import Foundation

@testable import Heeler

/// A small terminal emulator that reads the VT subset a cmux paint uses and
/// keeps the screens, history, modes, cursor and colors a real terminal would.
/// It shares no code with `CmuxGridEncoder`: cell widths come from the C
/// library's `wcwidth`, and every sequence is read from the bytes.
final class CmuxVTModel {
    struct Cell: Equatable {
        var text = ""
        var width = 1
        var isSpacer = false
        var style = CmuxGrid.Style.default

        static func == (lhs: Cell, rhs: Cell) -> Bool {
            lhs.visibleText == rhs.visibleText && lhs.width == rhs.width && lhs.isSpacer == rhs.isSpacer
                && lhs.style == rhs.style
        }

        var visibleText: String { text == " " ? "" : text }
    }

    struct ModeKey: Hashable {
        var code: Int
        var ansi: Bool
    }

    struct CursorState: Equatable {
        var row = 0
        var column = 0
        var visible = true
        var shape = CmuxGrid.Cursor.Shape.block
        var blinking = true
    }

    private(set) var columns: Int
    private(set) var rows: Int
    private(set) var primary: [[Cell]]
    private(set) var alternate: [[Cell]]
    private(set) var history: [[Cell]] = []
    private(set) var isAlternate = false
    private(set) var cursor = CursorState()
    private(set) var modes: [ModeKey: Bool] = [:]
    private(set) var foreground: CmuxGrid.RGB?
    private(set) var background: CmuxGrid.RGB?
    private(set) var cursorColor: CmuxGrid.RGB?
    private var palette: [CmuxGrid.RGB?] = Array(repeating: nil, count: 256)
    private var pen = CmuxGrid.Style.default
    private var wrapPending = false
    private var regionTop = 0
    private var regionBottom: Int
    private var savedByAlternate: (row: Int, column: Int)?
    private(set) var fullResets = 0

    init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
        regionBottom = rows - 1
        primary = Self.blankScreen(columns: columns, rows: rows)
        alternate = primary
        resetState()
    }

    var screen: [[Cell]] { isAlternate ? alternate : primary }

    func resize(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
        primary = Self.blankScreen(columns: columns, rows: rows)
        alternate = primary
        history = []
        cursor.row = 0
        cursor.column = 0
        regionTop = 0
        regionBottom = rows - 1
        wrapPending = false
    }

    /// A change of rows alone, as Ghostty makes it on the primary screen: blank
    /// rows under the cursor go first and then the top ones move to scrollback;
    /// growing takes scrollback back only with the cursor on the last row.
    func resizeRows(_ target: Int) {
        while primary.count > target {
            if primary.count - 1 > cursor.row, primary.last?.allSatisfy({ $0.visibleText.isEmpty }) == true {
                primary.removeLast()
            } else {
                history.append(primary.removeFirst())
                cursor.row = max(cursor.row - 1, 0)
            }
        }
        let pulls = cursor.row == primary.count - 1
        while primary.count < target {
            if pulls, let line = history.popLast() {
                primary.insert(line, at: 0)
                cursor.row += 1
            } else {
                primary.append(Array(repeating: Cell(), count: columns))
            }
        }
        rows = target
        alternate = Self.blankScreen(columns: columns, rows: target)
        regionTop = 0
        regionBottom = target - 1
        wrapPending = false
    }

    func mode(_ code: Int, ansi: Bool = false) -> Bool {
        if !ansi, Self.mouseEvents.contains(code) { return mouseEvent == code }
        if !ansi, Self.mouseFormats.contains(code) { return mouseFormat == code }
        return modes[ModeKey(code: code, ansi: ansi)] ?? Self.defaultMode(code: code, ansi: ansi)
    }

    /// Ghostty keeps one mouse event selector and one format. Setting a mode
    /// selects it; resetting any member of the group clears the selector.
    private static let mouseEvents: Set<Int> = [9, 1000, 1002, 1003]
    private static let mouseFormats: Set<Int> = [1005, 1006, 1015, 1016]
    private(set) var mouseEvent: Int?
    private(set) var mouseFormat: Int?

    func paletteColor(_ index: Int) -> CmuxGrid.RGB {
        palette[index] ?? Self.defaultPalette(index)
    }

    static func defaultMode(code: Int, ansi: Bool) -> Bool {
        (!ansi && [7, 25, 1007, 1035, 1036, 2027].contains(code)) || (ansi && code == 12)
    }

    private static func defaultPalette(_ index: Int) -> CmuxGrid.RGB {
        guard index >= 16 else { return CmuxGrid.RGB(1, 2, 3) }
        if index >= 232 {
            let level = UInt8(8 + 10 * (index - 232))
            return CmuxGrid.RGB(level, level, level)
        }
        let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
        let cube = index - 16
        return CmuxGrid.RGB(levels[cube / 36], levels[cube / 6 % 6], levels[cube % 6])
    }

    private static func blankScreen(columns: Int, rows: Int) -> [[Cell]] {
        Array(repeating: Array(repeating: Cell(), count: columns), count: rows)
    }

    private func resetState() {
        primary = Self.blankScreen(columns: columns, rows: rows)
        alternate = primary
        history = []
        isAlternate = false
        cursor = CursorState()
        modes = [:]
        mouseEvent = nil
        mouseFormat = nil
        foreground = nil
        background = nil
        cursorColor = nil
        palette = Array(repeating: nil, count: 256)
        pen = .default
        wrapPending = false
        regionTop = 0
        regionBottom = rows - 1
        savedByAlternate = nil
    }

    // MARK: Width

    /// Terminal cell width of one grapheme cluster: the first scalar's width,
    /// widened by emoji presentation. Zero for a cluster of marks alone. The
    /// ranges are generated from Python's Unicode data, not the encoder's table.
    static func width(of cluster: Character) -> Int {
        let scalars = Array(cluster.unicodeScalars)
        guard let first = scalars.first else { return 0 }
        if scalars.allSatisfy({ CmuxGridFixtureWidths.contains(CmuxGridFixtureWidths.zero, $0.value) }) { return 0 }
        if first.properties.isEmoji, scalars.contains("\u{FE0E}"), !scalars.contains("\u{200D}") { return 1 }
        if CmuxGridFixtureWidths.contains(CmuxGridFixtureWidths.wide, first.value) { return 2 }
        if first.properties.isEmojiPresentation { return 2 }
        if scalars.contains("\u{FE0F}"), first.properties.isEmoji { return 2 }
        return 1
    }

    // MARK: Parser

    private enum ParserState {
        case ground
        case escape
        case csi
        case osc
        case oscEscape
        case escapeIntermediate
    }

    private var state = ParserState.ground
    private var printable: [UInt8] = []
    private var sequence: [UInt8] = []

    func feed(_ data: Data) {
        for byte in data { step(byte) }
        flushPrintable()
    }

    private func step(_ byte: UInt8) {
        switch state {
        case .ground: ground(byte)
        case .escape: escape(byte)
        case .escapeIntermediate:
            if byte >= 0x30 { state = .ground }
        case .csi:
            sequence.append(byte)
            if (0x40...0x7E).contains(byte) {
                state = .ground
                csi(sequence)
            }
        case .osc:
            if byte == 0x07 {
                state = .ground
                osc(sequence)
            } else if byte == 0x1B {
                state = .oscEscape
            } else {
                sequence.append(byte)
            }
        case .oscEscape:
            state = .ground
            if byte == 0x5C { osc(sequence) }
        }
    }

    private func ground(_ byte: UInt8) {
        switch byte {
        case 0x1B:
            flushPrintable()
            state = .escape
        case 0x0A:
            flushPrintable()
            lineFeed()
        case 0x0D:
            flushPrintable()
            cursor.column = 0
            wrapPending = false
        case 0x00..<0x20, 0x7F:
            flushPrintable()
        default:
            printable.append(byte)
        }
    }

    private func escape(_ byte: UInt8) {
        switch byte {
        case 0x5B:
            sequence = []
            state = .csi
        case 0x5D:
            sequence = []
            state = .osc
        case 0x63:
            fullResets += 1
            resetState()
            state = .ground
        case 0x20...0x2F:
            state = .escapeIntermediate
        default:
            state = .ground
        }
    }

    private func flushPrintable() {
        guard !printable.isEmpty else { return }
        let text = String(decoding: printable, as: UTF8.self)
        printable = []
        for character in text { print(character) }
    }

    // MARK: Printing

    private func print(_ character: Character) {
        let width = Self.width(of: character)
        guard width > 0 else {
            attachMark(character)
            return
        }
        if wrapPending && mode(7) { wrapToNextLine() }
        if cursor.column + width > columns {
            if mode(7) {
                wrapToNextLine()
            } else {
                cursor.column = columns - width
            }
        }
        put(Cell(text: String(character), width: width, isSpacer: false, style: pen), row: cursor.row, column: cursor.column)
        if width == 2 {
            put(Cell(text: "", width: 1, isSpacer: true, style: pen), row: cursor.row, column: cursor.column + 1)
        }
        cursor.column += width
        if cursor.column >= columns {
            cursor.column = columns - 1
            wrapPending = true
        }
    }

    private func wrapToNextLine() {
        cursor.column = 0
        wrapPending = false
        lineFeed()
    }

    private func attachMark(_ mark: Character) {
        var column = cursor.column - (wrapPending ? 0 : 1)
        guard column >= 0 else { return }
        if screen[cursor.row][column].isSpacer { column -= 1 }
        guard column >= 0 else { return }
        withScreen { $0[cursor.row][column].text.append(mark) }
    }

    private func put(_ cell: Cell, row: Int, column: Int) {
        withScreen { screen in
            if screen[row][column].isSpacer, column > 0 { screen[row][column - 1] = Cell() }
            if screen[row][column].width == 2, column + 1 < columns { screen[row][column + 1] = Cell() }
            screen[row][column] = cell
        }
    }

    private func withScreen(_ body: (inout [[Cell]]) -> Void) {
        if isAlternate { body(&alternate) } else { body(&primary) }
    }

    private func blankRow() -> [Cell] {
        Array(repeating: Cell(style: CmuxGrid.Style(background: pen.background)), count: columns)
    }

    private func lineFeed() {
        wrapPending = false
        if cursor.row == regionBottom {
            scrollUp()
        } else if cursor.row < rows - 1 {
            cursor.row += 1
        }
    }

    private func scrollUp() {
        let fresh = blankRow()
        let full = regionTop == 0 && regionBottom == rows - 1
        withScreen { screen in
            let removed = screen.remove(at: regionTop)
            screen.insert(fresh, at: regionBottom)
            if full, !isAlternate { history.append(removed) }
        }
    }

    // MARK: Sequences

    private func csi(_ bytes: [UInt8]) {
        guard let final = bytes.last else { return }
        var body = Array(bytes.dropLast())
        let isPrivate = body.first == 0x3F
        if isPrivate { body.removeFirst() }
        let hasSpace = body.last == 0x20
        if hasSpace { body.removeLast() }
        let params = String(decoding: body, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
            .map { Int($0) }
        let first = params.first.flatMap { $0 } ?? 0
        switch (final, isPrivate) {
        case (0x6D, false): sgr(params)
        case (0x48, false), (0x66, false): moveTo(row: (params.first.flatMap { $0 } ?? 1), column: params.dropFirst().first.flatMap { $0 } ?? 1)
        case (0x47, false): setColumn(max(first, 1) - 1)
        case (0x4B, false): eraseLine(first)
        case (0x4A, false): eraseDisplay(first)
        case (0x72, false): setRegion(params)
        case (0x68, _): setMode(params, ansi: !isPrivate, on: true)
        case (0x6C, _): setMode(params, ansi: !isPrivate, on: false)
        case (0x71, false) where hasSpace: setCursorStyle(first)
        default: break
        }
    }

    private func moveTo(row: Int, column: Int) {
        let originTop = mode(6) ? regionTop : 0
        let limit = mode(6) ? regionBottom : rows - 1
        cursor.row = min(max(row, 1) - 1 + originTop, limit)
        cursor.column = min(max(column, 1) - 1, columns - 1)
        wrapPending = false
    }

    private func setColumn(_ column: Int) {
        cursor.column = min(column, columns - 1)
        wrapPending = false
    }

    private func eraseLine(_ mode: Int) {
        let range: Range<Int>
        switch mode {
        case 1: range = 0..<(cursor.column + 1)
        case 2: range = 0..<columns
        default: range = cursor.column..<columns
        }
        let fresh = Cell(style: CmuxGrid.Style(background: pen.background))
        let row = cursor.row
        withScreen { screen in
            for column in range { screen[row][column] = fresh }
        }
    }

    private func eraseDisplay(_ mode: Int) {
        let fresh = blankRow()
        let row = cursor.row
        withScreen { screen in
            switch mode {
            case 2:
                for index in 0..<rows { screen[index] = fresh }
            case 0:
                for index in (row + 1)..<max(rows, row + 1) { screen[index] = fresh }
            default:
                for index in 0..<row { screen[index] = fresh }
            }
        }
        if mode == 3 { history = [] }
    }

    private func setRegion(_ params: [Int?]) {
        let top = (params.first.flatMap { $0 } ?? 1) - 1
        let bottom = (params.dropFirst().first.flatMap { $0 } ?? rows) - 1
        guard top >= 0, bottom < rows, top < bottom else { return }
        regionTop = top
        regionBottom = bottom
        cursor.row = mode(6) ? top : 0
        cursor.column = 0
        wrapPending = false
    }

    private func setCursorStyle(_ value: Int) {
        switch value {
        case 0, 1: (cursor.shape, cursor.blinking) = (.block, true)
        case 2: (cursor.shape, cursor.blinking) = (.block, false)
        case 3: (cursor.shape, cursor.blinking) = (.underline, true)
        case 4: (cursor.shape, cursor.blinking) = (.underline, false)
        case 5: (cursor.shape, cursor.blinking) = (.bar, true)
        case 6: (cursor.shape, cursor.blinking) = (.bar, false)
        default: break
        }
    }

    private func setMode(_ params: [Int?], ansi: Bool, on: Bool) {
        for case let code? in params {
            if !ansi, code == 1049 {
                switchScreen(toAlternate: on)
                continue
            }
            modes[ModeKey(code: code, ansi: ansi)] = on
            if !ansi, Self.mouseEvents.contains(code) { mouseEvent = on ? code : nil }
            if !ansi, Self.mouseFormats.contains(code) { mouseFormat = on ? code : nil }
            if !ansi, code == 25 { cursor.visible = on }
            if !ansi, code == 6 {
                cursor.row = on ? regionTop : 0
                cursor.column = 0
                wrapPending = false
            }
        }
    }

    private func switchScreen(toAlternate: Bool) {
        guard toAlternate != isAlternate else { return }
        if toAlternate {
            savedByAlternate = (cursor.row, cursor.column)
            alternate = Self.blankScreen(columns: columns, rows: rows)
            isAlternate = true
        } else {
            isAlternate = false
            if let saved = savedByAlternate { (cursor.row, cursor.column) = saved }
        }
        wrapPending = false
    }

    private func sgr(_ params: [Int?]) {
        let codes = params.isEmpty ? [0] : params.map { $0 ?? 0 }
        var index = 0
        while index < codes.count {
            let code = codes[index]
            index += 1
            switch code {
            case 0: pen = .default
            case 1: pen.flags.insert(.bold)
            case 2: pen.flags.insert(.faint)
            case 3: pen.flags.insert(.italic)
            case 4: pen.flags.insert(.underline)
            case 5: pen.flags.insert(.blink)
            case 7: pen.flags.insert(.inverse)
            case 8: pen.flags.insert(.invisible)
            case 9: pen.flags.insert(.strikethrough)
            case 53: pen.flags.insert(.overline)
            case 22: pen.flags.subtract([.bold, .faint])
            case 23: pen.flags.remove(.italic)
            case 24: pen.flags.remove(.underline)
            case 25: pen.flags.remove(.blink)
            case 27: pen.flags.remove(.inverse)
            case 28: pen.flags.remove(.invisible)
            case 29: pen.flags.remove(.strikethrough)
            case 55: pen.flags.remove(.overline)
            case 30...37: pen.foreground = .palette(code - 30)
            case 90...97: pen.foreground = .palette(code - 90 + 8)
            case 40...47: pen.background = .palette(code - 40)
            case 100...107: pen.background = .palette(code - 100 + 8)
            case 39: pen.foreground = .default
            case 49: pen.background = .default
            case 38, 48:
                guard let color = extendedColor(codes, at: &index) else { return }
                if code == 38 { pen.foreground = color } else { pen.background = color }
            default: break
            }
        }
    }

    private func extendedColor(_ codes: [Int], at index: inout Int) -> CmuxGrid.Style.Color? {
        guard index < codes.count else { return nil }
        let kind = codes[index]
        index += 1
        if kind == 5, index < codes.count {
            defer { index += 1 }
            return .palette(codes[index])
        }
        if kind == 2, index + 2 < codes.count {
            defer { index += 3 }
            return .rgb(CmuxGrid.RGB(UInt8(codes[index]), UInt8(codes[index + 1]), UInt8(codes[index + 2])))
        }
        return nil
    }

    private func osc(_ bytes: [UInt8]) {
        let text = String(decoding: bytes, as: UTF8.self)
        let parts = text.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard let command = parts.first.flatMap({ Int($0) }) else { return }
        switch command {
        case 4: oscPalette(Array(parts.dropFirst()))
        case 10: foreground = parts.dropFirst().first.flatMap(Self.parseColor)
        case 11: background = parts.dropFirst().first.flatMap(Self.parseColor)
        case 12: cursorColor = parts.dropFirst().first.flatMap(Self.parseColor)
        case 104: oscPaletteReset(Array(parts.dropFirst()))
        case 110: foreground = nil
        case 111: background = nil
        case 112: cursorColor = nil
        default: break
        }
    }

    private func oscPaletteReset(_ parts: [String]) {
        let slots = parts.compactMap { Int($0) }
        if slots.isEmpty {
            palette = Array(repeating: nil, count: 256)
        } else {
            for slot in slots where (0..<256).contains(slot) { palette[slot] = nil }
        }
    }

    private func oscPalette(_ parts: [String]) {
        var index = 0
        while index + 1 < parts.count {
            if let slot = Int(parts[index]), (0..<256).contains(slot), let color = Self.parseColor(parts[index + 1]) {
                palette[slot] = color
            }
            index += 2
        }
    }

    private static func parseColor(_ text: String) -> CmuxGrid.RGB? {
        guard text.hasPrefix("rgb:") else { return nil }
        let channels = text.dropFirst(4).split(separator: "/").compactMap { UInt8($0, radix: 16) }
        guard channels.count == 3 else { return nil }
        return CmuxGrid.RGB(channels[0], channels[1], channels[2])
    }
}
