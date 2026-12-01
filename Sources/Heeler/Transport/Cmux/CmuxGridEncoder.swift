import Foundation

/// Turns the `render_grid` frames cmux replays into VT bytes for the app's
/// terminal. The first grid, and any grid the terminal cannot be patched to,
/// is a full paint: a reset, the theme, scrollback, every row, the modes and
/// the cursor. Every later grid is a patch of the rows, modes, cursor and
/// colors that differ from the one painted before, and scrollback the Mac
/// gained is pushed into the terminal's history line by line, so history is
/// never painted twice.
///
/// The encoder holds what it painted, so one encoder serves one terminal. The
/// caller sizes that terminal to the grid's columns and rows before it feeds a
/// paint.
struct CmuxGridEncoder: Sendable {
    struct Paint: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            /// Reset and paint everything.
            case full
            /// Only what changed since the last paint.
            case diff
            /// The grid equals the last paint; there are no bytes.
            case unchanged
            /// There was no grid to paint, or it was not a whole screen; the
            /// terminal keeps what it shows.
            case skipped
        }

        var bytes: Data
        var kind: Kind
    }

    /// Whether the Mac's theme colors and palette are sent to the terminal.
    var applyTheme: Bool
    private var painted: Painted?

    init(applyTheme: Bool = true) {
        self.applyTheme = applyTheme
    }

    /// The terminal no longer shows what was painted (a new terminal, or a
    /// reconnect): the next grid is a full paint.
    mutating func forget() {
        painted = nil
    }

    @discardableResult
    mutating func encode(_ grid: CmuxGrid?) -> Paint {
        guard let grid, grid.isFull else { return Paint(bytes: Data(), kind: .skipped) }
        let next = Painted(grid)
        defer { painted = next }
        guard let previous = painted, previous.canPatch(to: next) else {
            return Paint(bytes: bytes(Painted.blank(like: next), next, fresh: true), kind: .full)
        }
        let patch = bytes(previous, next, fresh: false)
        return Paint(bytes: patch, kind: patch.isEmpty ? .unchanged : .diff)
    }

    private func bytes(_ old: Painted, _ new: Painted, fresh: Bool) -> Data {
        var plan = Plan(old: old, new: new, fresh: fresh, applyTheme: applyTheme)
        plan.run()
        return Data(plan.writer.bytes)
    }
}

// MARK: - What was painted

extension CmuxGridEncoder {
    fileprivate struct Run: Equatable {
        var column: Int
        var width: Int
        var text: String
        var style: CmuxGrid.Style
    }

    fileprivate typealias Line = [Run]

    fileprivate struct ModeKey: Hashable {
        var code: Int
        var ansi: Bool
    }

    /// A grid reduced to what painting compares: rows as runs of styled text,
    /// scrollback the same, and the modes by key.
    fileprivate struct Painted {
        var surfaceID: String
        var epoch: String
        var columns: Int
        var rows: Int
        var screen: CmuxGrid.Screen
        var lines: [Line]
        var history: [Line]
        var modes: [ModeKey: Bool]
        var cursor: CmuxGrid.Cursor?
        var theme: CmuxGrid.Theme?

        init(_ grid: CmuxGrid) {
            surfaceID = grid.surfaceID
            epoch = grid.renderEpoch
            columns = grid.columns
            rows = grid.rows
            screen = grid.activeScreen
            lines = Self.lines(grid.rowSpans, count: grid.rows, columns: grid.columns)
            history = Self.lines(grid.scrollbackSpans, count: grid.scrollbackRows, columns: grid.columns)
            modes = Dictionary(
                grid.modes.map { (ModeKey(code: $0.code, ansi: $0.ansi), $0.on) }, uniquingKeysWith: { _, last in last })
            cursor = grid.cursor
            theme = grid.theme
        }

        private init(like other: Painted) {
            surfaceID = other.surfaceID
            epoch = other.epoch
            columns = other.columns
            rows = other.rows
            screen = .primary
            lines = Array(repeating: [], count: other.rows)
            history = []
            modes = [:]
        }

        /// The terminal right after a reset, as `like` is sized.
        static func blank(like other: Painted) -> Painted {
            Painted(like: other)
        }

        private static func lines(_ spans: [CmuxGrid.Span], count: Int, columns: Int) -> [Line] {
            var lines = [Line](repeating: [], count: count)
            for span in spans where !span.text.isEmpty {
                guard lines.indices.contains(span.row), (0..<columns).contains(span.column) else { continue }
                let width = span.cellWidth ?? span.text.reduce(0) { $0 + CmuxCellWidth.of($1) }
                guard width > 0, span.column + width <= columns else { continue }
                lines[span.row].append(Run(column: span.column, width: width, text: span.text, style: span.style))
            }
            for index in lines.indices where lines[index].count > 1 {
                lines[index].sort { $0.column < $1.column }
            }
            return lines
        }

        var autowrap: Bool { modes[ModeKey(code: 7, ansi: false)] ?? true }
        var originMode: Bool { modes[ModeKey(code: 6, ansi: false)] ?? false }

        func canPatch(to next: Painted) -> Bool {
            guard surfaceID == next.surfaceID, epoch == next.epoch, columns == next.columns, rows == next.rows,
                screen == next.screen
            else { return false }
            return screen == .alternate ? history == next.history : Self.linesPushed(from: history, to: next.history) != nil
        }

        /// How many lines `to` gained at its end over `from`, or nil when `to`
        /// is not `from` grown. The Mac drops its oldest lines at a limit, so
        /// `from` may have lost a head that `to` lacks.
        static func linesPushed(from old: [Line], to new: [Line]) -> Int? {
            if old.isEmpty { return new.count }
            guard let first = new.first else { return old.count == 0 ? 0 : nil }
            for dropped in 0..<old.count where old[dropped] == first {
                let overlap = old.count - dropped
                if overlap <= new.count, old[dropped...] == new[..<overlap] { return new.count - overlap }
            }
            return nil
        }
    }
}

// MARK: - Painting

extension CmuxGridEncoder {
    /// One patch from `old` to `new`, written in the order a terminal needs:
    /// reset, colors, history, rows, modes, cursor.
    fileprivate struct Plan {
        var writer = CmuxVTWriter(capacity: 4096)
        let old: Painted
        let new: Painted
        let fresh: Bool
        let applyTheme: Bool
        private var shadow: [Line]
        private var began = false

        init(old: Painted, new: Painted, fresh: Bool, applyTheme: Bool) {
            self.old = old
            self.new = new
            self.fresh = fresh
            self.applyTheme = applyTheme
            shadow = old.lines
        }

        mutating func run() {
            if fresh { writer.raw("\u{1B}c") }
            if applyTheme { sendTheme() }
            sendModes(early: true)
            pushHistory()
            paintRows()
            sendModes(early: false)
            sendWrapAndOrigin()
            sendCursor()
            writer.resetPen()
        }

        // MARK: Painting

        /// Before the first cell is written: no autowrap, no origin, a full
        /// scroll region, so absolute positions mean what they say.
        private mutating func beginPainting() {
            guard !began else { return }
            began = true
            writer.privateMode(7, ansi: false, on: false)
            writer.privateMode(6, ansi: false, on: false)
            writer.raw("\u{1B}[r")
        }

        private mutating func pushHistory() {
            let pushed = new.screen == .alternate ? 0 : (Painted.linesPushed(from: old.history, to: new.history) ?? 0)
            var lines = Array(new.history.suffix(pushed))
            if fresh, new.screen == .alternate { lines = new.history }
            var start = 0
            while start < lines.count {
                let count = min(new.rows, lines.count - start)
                beginPainting()
                for index in 0..<count where shadow[index] != lines[start + index] {
                    paintRow(index, lines[start + index])
                }
                writer.moveTo(row: new.rows - 1, column: 0)
                writer.lineFeeds(count)
                shadow.removeFirst(count)
                shadow.append(contentsOf: repeatElement([], count: count))
                start += count
            }
            if fresh, new.screen == .alternate {
                writer.privateMode(1049, ansi: false, on: true)
                shadow = Array(repeating: [], count: new.rows)
            }
        }

        private mutating func paintRows() {
            for row in 0..<new.rows where shadow[row] != new.lines[row] {
                beginPainting()
                paintRow(row, new.lines[row])
                shadow[row] = new.lines[row]
            }
        }

        private mutating func paintRow(_ row: Int, _ line: Line) {
            writer.moveTo(row: row, column: 0)
            if !shadow[row].isEmpty { writer.eraseLine() }
            for run in line { paint(run) }
            shadow[row] = line
        }

        private mutating func paint(_ run: Run) {
            writer.setPen(run.style)
            if run.text.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) {
                writer.plain(run.text, at: run.column)
                return
            }
            let clusters = run.text.map { ($0, CmuxCellWidth.of($0)) }
            guard clusters.reduce(0, { $0 + $1.1 }) == run.width else {
                writer.untrusted(Self.printable(run.text), at: run.column)
                return
            }
            var column = run.column
            for (cluster, width) in clusters {
                let text = Self.printable(String(cluster))
                if width == 0 {
                    writer.untrusted(text, at: column)
                } else if width == 1, text.utf8.count == 1 {
                    writer.plain(text, at: column)
                } else {
                    writer.cluster(text, at: column)
                }
                column += width
            }
        }

        /// Control characters would act on the terminal; the grid's text is
        /// content, so they become spaces.
        private static func printable(_ text: String) -> String {
            guard text.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) else {
                return text
            }
            return String(String.UnicodeScalarView(text.unicodeScalars.map {
                $0.value < 0x20 || (0x7F...0x9F).contains($0.value) ? " " : $0
            }))
        }

        // MARK: Modes, cursor, colors

        private static let handledApart: Set<Int> = [6, 7, 25, 47, 1047, 1048, 1049]

        /// Modes that decide how text lands in cells, so they are set before
        /// any is painted: grapheme clustering (2027) joins a ZWJ sequence or a
        /// base and its marks into one cell, or leaves them as several.
        private static let beforePainting: Set<Int> = [2027]

        private static func isEarly(_ key: ModeKey) -> Bool {
            !key.ansi && beforePainting.contains(key.code)
        }

        private mutating func sendModes(early: Bool) {
            let keys = new.modes.keys.sorted { ($0.ansi ? 0 : 1, $0.code) < ($1.ansi ? 0 : 1, $1.code) }
            for key in keys where Self.isEarly(key) == early && (key.ansi || !Self.handledApart.contains(key.code)) {
                guard let value = new.modes[key], fresh || old.modes[key] != value else { continue }
                writer.privateMode(key.code, ansi: key.ansi, on: value)
            }
        }

        /// Autowrap and origin mode were turned off to paint; they return to
        /// what the grid says, or change if nothing was painted.
        private mutating func sendWrapAndOrigin() {
            if began {
                if new.autowrap { writer.privateMode(7, ansi: false, on: true) }
                if new.originMode { writer.privateMode(6, ansi: false, on: true) }
                return
            }
            if new.autowrap != old.autowrap { writer.privateMode(7, ansi: false, on: new.autowrap) }
            if new.originMode != old.originMode { writer.privateMode(6, ansi: false, on: new.originMode) }
        }

        private mutating func sendCursor() {
            let moved = fresh || began || new.originMode != old.originMode
            guard moved || new.cursor != old.cursor else { return }
            guard let cursor = new.cursor else {
                writer.privateMode(25, ansi: false, on: false)
                return
            }
            if fresh || cursor.shape != old.cursor?.shape || cursor.blinking != old.cursor?.blinking {
                writer.csi(Self.cursorStyle(cursor), intermediate: 0x20, final: 0x71)
            }
            writer.privateMode(25, ansi: false, on: cursor.visible)
            writer.moveTo(row: min(max(cursor.row, 0), new.rows - 1), column: min(max(cursor.column, 0), new.columns - 1))
        }

        private static func cursorStyle(_ cursor: CmuxGrid.Cursor) -> Int {
            switch cursor.shape {
            case .block, .blockHollow: return cursor.blinking ? 1 : 2
            case .underline: return cursor.blinking ? 3 : 4
            case .bar: return cursor.blinking ? 5 : 6
            }
        }

        private mutating func sendTheme() {
            guard let theme = new.theme else {
                if !fresh, old.theme != nil { writer.resetDynamicColors() }
                return
            }
            let before = fresh ? nil : old.theme
            let colors: [(Int, CmuxGrid.RGB?, CmuxGrid.RGB?)] = [
                (10, theme.foreground, before?.foreground), (11, theme.background, before?.background),
                (12, theme.cursor, before?.cursor),
            ]
            for (code, color, previous) in colors {
                if let color, color != previous { writer.dynamicColor(code, color) }
            }
            var entries: [(index: Int, color: CmuxGrid.RGB)] = []
            for (index, color) in theme.palette.enumerated() {
                let previous = before.flatMap { $0.palette.indices.contains(index) ? $0.palette[index] : nil }
                let isStandard = index >= 16 && color == CmuxGridEncoder.standardPaletteColor(index)
                guard previous.map({ $0 != color }) ?? !isStandard else { continue }
                entries.append((index, color))
            }
            writer.palette(entries)
            if let before, before.palette.count > theme.palette.count {
                writer.resetPalette(Array(theme.palette.count..<before.palette.count))
            }
        }
    }

    /// The xterm 256-color palette a terminal starts with above its 16.
    fileprivate static func standardPaletteColor(_ index: Int) -> CmuxGrid.RGB {
        if index >= 232 {
            let level = UInt8(8 + 10 * (index - 232))
            return CmuxGrid.RGB(level, level, level)
        }
        let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
        let cube = index - 16
        return CmuxGrid.RGB(levels[cube / 36], levels[cube / 6 % 6], levels[cube % 6])
    }
}
