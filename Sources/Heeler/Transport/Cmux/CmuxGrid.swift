import Foundation

/// A cmux `render_grid` frame (`format` `cmux.render-grid.v1`), the styled
/// screen `mobile.terminal.replay` returns for one surface. Decoding keeps what
/// painting needs: cells, styles, modes, cursor, scrollback and the theme.
struct CmuxGrid: Sendable, Equatable, Decodable {
    static let format = "cmux.render-grid.v1"

    var surfaceID: String
    var anchor: String?
    var renderEpoch: String
    var columns: Int
    var rows: Int
    var isFull: Bool
    var activeScreen: Screen
    var cursor: Cursor?
    var modes: [Mode]
    var rowSpans: [Span]
    var scrollbackSpans: [Span]
    var scrollbackRows: Int
    private(set) var scrollbackUnchanged = false
    private(set) var maxScrollbackRows: Int?
    private(set) var openingHistory: OpeningHistory?

    /// The first deep replay, shared by decoded successors so a slow reader
    /// can install its history after the viewport, even if it skipped the replay.
    final class OpeningHistory: Sendable, Equatable {
        let spans: [Span]
        let rows: Int
        let total: UInt64?
        let budget: Int

        init(_ grid: CmuxGrid, budget: Int) {
            spans = grid.scrollbackSpans
            rows = grid.scrollbackRows
            total = grid.historyRows
            self.budget = budget
        }

        static func == (lhs: OpeningHistory, rhs: OpeningHistory) -> Bool { lhs === rhs }
    }

    /// Performed once by an encoder that missed the deep replay. Cells the
    /// current poll carries come from that poll; the seed supplies its prefix.
    func includingOpeningHistory(_ seed: OpeningHistory) -> Self {
        let pushed = Self.growth(from: seed.total, to: historyRows) ?? 0
        let prefix = seed.rows - (scrollbackRows - pushed)
        guard prefix > 0, prefix <= seed.rows, prefix <= Limits.history - scrollbackRows else { return self }
        var grid = self
        grid.scrollbackRows += prefix
        grid.maxScrollbackRows = max(seed.budget, grid.scrollbackRows)
        grid.scrollbackUnchanged = false
        grid.scrollbackSpans = seed.spans.filter { $0.row < prefix }
        grid.scrollbackSpans += scrollbackSpans.compactMap { span in
            guard (0..<scrollbackRows).contains(span.row) else { return nil }
            var moved = span
            moved.row += prefix
            return moved
        }
        return grid
    }

    private static func growth(from before: UInt64?, to after: UInt64?) -> Int? {
        if before == nil && after == nil { return 0 }
        guard let before, let after, after >= before else { return nil }
        return Int(exactly: after - before)
    }

    private mutating func carryOpeningHistory(from previous: Self?) {
        guard let previous, let budget = maxScrollbackRows, budget > 0, scrollbackRows > 0,
              previous.surfaceID == surfaceID, previous.renderEpoch == renderEpoch,
              previous.columns == columns, previous.rows == rows, previous.activeScreen == activeScreen
        else { return }
        if previous.maxScrollbackRows == 0 {
            openingHistory = OpeningHistory(self, budget: budget)
            return
        }
        guard let seed = previous.openingHistory, previous.rowSpaceRevision == rowSpaceRevision,
              let totalGrowth = Self.growth(from: seed.total, to: historyRows), totalGrowth < scrollbackRows,
              let pushed = Self.growth(from: previous.historyRows, to: historyRows)
        else { return }
        if scrollbackUnchanged && previous.scrollbackRows == scrollbackRows && pushed == 0 {
            openingHistory = seed
            return
        }
        if scrollbackRows < previous.scrollbackRows {
            // A smaller history at the same budget was cleared or rewritten.
            guard budget < (previous.maxScrollbackRows ?? 0), scrollbackRows == budget else { return }
        }
        let kept = scrollbackRows - pushed
        guard kept > 0, kept <= previous.scrollbackRows else { return }
        let offset = previous.scrollbackRows - kept
        let prior = previous.scrollbackSpans.lazy.filter { $0.row >= offset && $0.row < previous.scrollbackRows }
        let current = scrollbackSpans.lazy.filter { $0.row >= 0 && $0.row < kept }
        if prior.elementsEqual(current, by: { old, new in
            var adjusted = old
            adjusted.row -= offset
            return adjusted == new
        }) {
            openingHistory = seed
        }
    }
    var theme: Theme?
    /// Lines the producer has pushed into history in all, and which numbering
    /// its rows had when it counted them (it changes when retained rows move).
    var historyRows: UInt64?
    var rowSpaceRevision: UInt64?

    /// What one frame may ask of the app. The wire is another program's, so a
    /// frame past these is malformed and is not painted.
    enum Limits {
        static let columns = 2000
        static let rows = 1000
        static let history = 100_000
        static let palette = 256
    }

    /// A terminal's size in cells.
    struct Size: Sendable, Equatable {
        var columns: Int
        var rows: Int

        var isWithinLimits: Bool {
            (1...Limits.columns).contains(columns) && (1...Limits.rows).contains(rows)
        }
    }

    /// Whether the frame is within `Limits`, whoever built it.
    var isPaintable: Bool {
        (1...Limits.columns).contains(columns) && (1...Limits.rows).contains(rows)
            && (0...Limits.history).contains(scrollbackRows) && (theme?.palette.count ?? 0) <= Limits.palette
    }

    /// A viewport-anchored primary frame can contain the Mac's scrollback.
    var showsLiveRows: Bool { isFull && isPaintable && (activeScreen == .alternate || anchor == "screen") }

    enum Screen: String, Sendable, Equatable, Decodable {
        case primary
        case alternate
    }

    struct Mode: Sendable, Equatable, Decodable, Hashable {
        var code: Int
        var ansi: Bool
        var on: Bool

        init(code: Int, ansi: Bool = false, on: Bool) {
            self.code = code
            self.ansi = ansi
            self.on = on
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            code = try container.decode(Int.self, forKey: .code)
            ansi = try container.decodeIfPresent(Bool.self, forKey: .ansi) ?? false
            on = try container.decode(Bool.self, forKey: .on)
        }

        private enum Keys: String, CodingKey { case code, ansi, on }
    }

    struct Cursor: Sendable, Equatable, Decodable {
        enum Shape: String, Sendable, Equatable, Decodable {
            case block
            case bar
            case underline
            case blockHollow = "block_hollow"
        }

        var row: Int
        var column: Int
        var visible: Bool
        var shape: Shape
        var blinking: Bool

        init(row: Int, column: Int, visible: Bool = true, shape: Shape = .block, blinking: Bool = false) {
            self.row = row
            self.column = column
            self.visible = visible
            self.shape = shape
            self.blinking = blinking
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            row = try container.decode(Int.self, forKey: .row)
            column = try container.decode(Int.self, forKey: .column)
            visible = try container.decodeIfPresent(Bool.self, forKey: .visible) ?? true
            shape = try container.decodeIfPresent(Shape.self, forKey: .style) ?? .block
            blinking = try container.decodeIfPresent(Bool.self, forKey: .blinking) ?? false
        }

        private enum Keys: String, CodingKey { case row, column, visible, style, blinking }
    }

    /// One run of text on a row, in one style. `cellWidth` is the columns the
    /// run covers; wide characters and combining marks make it differ from the
    /// character count.
    struct Span: Sendable, Equatable {
        var row: Int
        var column: Int
        var text: String
        var cellWidth: Int?
        var style: Style

        init(row: Int, column: Int, text: String, cellWidth: Int? = nil, style: Style = .default) {
            self.row = row
            self.column = column
            self.text = text
            self.cellWidth = cellWidth
            self.style = style
        }

        fileprivate init(_ raw: RawSpan, styles: [Int: Style]) {
            self.init(
                row: raw.row, column: raw.column, text: raw.text, cellWidth: raw.cellWidth,
                style: styles[raw.styleID] ?? .default)
        }
    }

    /// A style's resolved attributes. Ids are not part of it: the producer
    /// numbers styles again on every capture, so two frames compare by value.
    struct Style: Sendable, Hashable {
        enum Color: Sendable, Hashable {
            case `default`
            case palette(Int)
            case rgb(RGB)
        }

        static let `default` = Style()

        var foreground: Color = .default
        var background: Color = .default
        var flags: Flags = []

        struct Flags: OptionSet, Sendable, Hashable {
            let rawValue: UInt16
            static let bold = Flags(rawValue: 1 << 0)
            static let faint = Flags(rawValue: 1 << 1)
            static let italic = Flags(rawValue: 1 << 2)
            static let underline = Flags(rawValue: 1 << 3)
            static let blink = Flags(rawValue: 1 << 4)
            static let inverse = Flags(rawValue: 1 << 5)
            static let invisible = Flags(rawValue: 1 << 6)
            static let strikethrough = Flags(rawValue: 1 << 7)
            static let overline = Flags(rawValue: 1 << 8)
        }

        init(foreground: Color = .default, background: Color = .default, flags: Flags = []) {
            self.foreground = foreground
            self.background = background
            self.flags = flags
        }

        fileprivate init(raw: RawStyle) {
            foreground = Self.color(source: raw.foregroundSource, index: raw.foregroundPaletteIndex, hex: raw.foreground)
            background = Self.color(source: raw.backgroundSource, index: raw.backgroundPaletteIndex, hex: raw.background)
            let table: [(Bool?, Flags)] = [
                (raw.bold, .bold), (raw.faint, .faint), (raw.italic, .italic), (raw.underline, .underline),
                (raw.blink, .blink), (raw.inverse, .inverse), (raw.invisible, .invisible),
                (raw.strikethrough, .strikethrough), (raw.overline, .overline),
            ]
            for (isSet, flag) in table where isSet == true { flags.insert(flag) }
        }

        /// A frame without `*_source` fields is a legacy producer's: its colors
        /// are literal RGB, where a current producer marks defaults and palette
        /// entries so they follow the terminal's theme.
        private static func color(source: String?, index: Int?, hex: String?) -> Color {
            switch source {
            case "default":
                return .default
            case "palette":
                if let index, (0...255).contains(index) { return .palette(index) }
            default:
                break
            }
            return RGB(hex: hex).map(Color.rgb) ?? .default
        }
    }

    struct RGB: Sendable, Hashable {
        var red: UInt8
        var green: UInt8
        var blue: UInt8

        init(_ red: UInt8, _ green: UInt8, _ blue: UInt8) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        init?(hex: String?) {
            guard var hex, !hex.isEmpty else { return nil }
            if hex.hasPrefix("#") { hex.removeFirst() }
            guard hex.utf8.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
            self.init(UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF))
        }
    }

    /// The Mac terminal's colors: the default foreground and background, the
    /// cursor and the palette (16 or 256 entries).
    struct Theme: Sendable, Equatable {
        var foreground: RGB?
        var background: RGB?
        var cursor: RGB?
        var palette: [RGB]
    }

    init(
        surfaceID: String = "", renderEpoch: String = "", columns: Int, rows: Int, isFull: Bool = true,
        activeScreen: Screen = .primary, cursor: Cursor? = nil, modes: [Mode] = [], rowSpans: [Span] = [],
        scrollbackSpans: [Span] = [], scrollbackRows: Int = 0, theme: Theme? = nil,
        historyRows: UInt64? = nil, rowSpaceRevision: UInt64? = nil, anchor: String? = nil
    ) {
        self.anchor = anchor
        self.historyRows = historyRows
        self.rowSpaceRevision = rowSpaceRevision
        self.surfaceID = surfaceID
        self.renderEpoch = renderEpoch
        self.columns = columns
        self.rows = rows
        self.isFull = isFull
        self.activeScreen = activeScreen
        self.cursor = cursor
        self.modes = modes
        self.rowSpans = rowSpans
        self.scrollbackSpans = scrollbackSpans
        self.scrollbackRows = scrollbackRows
        self.theme = theme
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let format = try container.decode(String.self, forKey: .format)
        guard format == Self.format else {
            throw DecodingError.dataCorruptedError(
                forKey: .format, in: container, debugDescription: "Unknown render grid format \(format)")
        }
        let columns = try container.decode(Int.self, forKey: .columns)
        let rows = try container.decode(Int.self, forKey: .rows)
        let scrollbackRows = try container.decodeIfPresent(Int.self, forKey: .scrollbackRows) ?? 0
        guard Size(columns: columns, rows: rows).isWithinLimits, (0...Limits.history).contains(scrollbackRows) else {
            throw DecodingError.dataCorruptedError(
                forKey: .columns, in: container,
                debugDescription: "\(columns)x\(rows) with \(scrollbackRows) history rows is out of range")
        }
        let styles = Dictionary(
            (try container.decodeIfPresent([StyleRecord].self, forKey: .styles) ?? []).map { ($0.id, $0.style) },
            uniquingKeysWith: { first, _ in first })
        let theme = try container.decodeIfPresent(ThemeRecord.self, forKey: .terminalTheme)
        let overrides = try ColorOverrides(container: container)
        self.init(
            surfaceID: try container.decodeIfPresent(String.self, forKey: .surfaceID) ?? "",
            renderEpoch: try container.decodeIfPresent(String.self, forKey: .renderEpoch) ?? "",
            columns: columns,
            rows: rows,
            isFull: try container.decodeIfPresent(Bool.self, forKey: .full) ?? true,
            activeScreen: try container.decodeIfPresent(Screen.self, forKey: .activeScreen) ?? .primary,
            cursor: try container.decodeIfPresent(Cursor.self, forKey: .cursor),
            modes: try container.decodeIfPresent([Mode].self, forKey: .modes) ?? [],
            rowSpans: (try container.decodeIfPresent([RawSpan].self, forKey: .rowSpans) ?? [])
                .map { Span($0, styles: styles) },
            scrollbackSpans: (try container.decodeIfPresent([RawSpan].self, forKey: .scrollbackSpans) ?? [])
                .map { Span($0, styles: styles) },
            scrollbackRows: scrollbackRows,
            theme: overrides.merged(into: theme?.theme),
            historyRows: (try? container.decodeIfPresent(UInt64.self, forKey: .historyRows)) ?? nil,
            rowSpaceRevision: (try? container.decodeIfPresent(UInt64.self, forKey: .rowSpaceRevision)) ?? nil,
            anchor: try container.decodeIfPresent(String.self, forKey: .anchor))
        guard isPaintable else {
            throw DecodingError.dataCorruptedError(
                forKey: .columns, in: container,
                debugDescription: "\(columns)x\(rows) with \(scrollbackRows) history rows is out of range")
        }
    }

    /// Decodes a `cmux.render-grid.v1` frame (full or compact wire delta) against
    /// the previous frame for the same attachment.
    static func decodeWire(from data: Data, previous: CmuxGrid?) throws -> CmuxGrid {
        let decoder = JSONDecoder()
        let wire = try decoder.decode(WireFrame.self, from: data)
        return try wire.resolve(previous: previous)
    }

    static func decodeWireEnvelope(from line: Data, previous: CmuxGrid?) throws -> CmuxGrid {
        let envelope = try JSONDecoder().decode(WireEnvelope.self, from: line)
        return try envelope.grid.resolve(previous: previous)
    }

    private struct WireEnvelope: Decodable {
        let grid: WireFrame
    }

    private struct WireFrame: Decodable {
        let surfaceID: String
        let anchor: String?
        let renderEpoch: String
        let columns: Int
        let rows: Int
        let isFull: Bool
        let activeScreen: Screen
        let cursor: Cursor?
        let modes: [Mode]
        let rowSpans: [Span]
        let scrollbackSpans: [Span]
        let scrollbackRows: Int
        let maxScrollbackRows: Int?
        let theme: Theme?
        let historyRows: UInt64?
        let rowSpaceRevision: UInt64?
        let themeUnchanged: Bool
        let modesUnchanged: Bool
        let scrollbackUnchanged: Bool
        let scrollbackSpansDelta: Bool
        let scrollbackPushed: Int
        let rowSpansDelta: Bool
        let dirtyRows: [Int]

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            let format = try container.decode(String.self, forKey: .format)
            guard format == CmuxGrid.format else {
                throw DecodingError.dataCorruptedError(
                    forKey: .format, in: container, debugDescription: "Unknown render grid format \(format)")
            }
            let columns = try container.decode(Int.self, forKey: .columns)
            let rows = try container.decode(Int.self, forKey: .rows)
            let scrollbackRows = try container.decodeIfPresent(Int.self, forKey: .scrollbackRows) ?? 0
            guard Size(columns: columns, rows: rows).isWithinLimits,
                  (0...Limits.history).contains(scrollbackRows)
            else {
                throw DecodingError.dataCorruptedError(
                    forKey: .columns, in: container,
                    debugDescription: "\(columns)x\(rows) with \(scrollbackRows) history rows is out of range")
            }
            let styles = Dictionary(
                (try container.decodeIfPresent([StyleRecord].self, forKey: .styles) ?? []).map { ($0.id, $0.style) },
                uniquingKeysWith: { first, _ in first })
            let themeRecord = try container.decodeIfPresent(ThemeRecord.self, forKey: .terminalTheme)
            let overrides = try ColorOverrides(container: container)

            self.surfaceID = try container.decodeIfPresent(String.self, forKey: .surfaceID) ?? ""
            self.anchor = try container.decodeIfPresent(String.self, forKey: .anchor)
            self.renderEpoch = try container.decodeIfPresent(String.self, forKey: .renderEpoch) ?? ""
            self.columns = columns
            self.rows = rows
            self.isFull = try container.decodeIfPresent(Bool.self, forKey: .full) ?? true
            self.activeScreen = try container.decodeIfPresent(Screen.self, forKey: .activeScreen) ?? .primary
            self.cursor = try container.decodeIfPresent(Cursor.self, forKey: .cursor)
            self.modes = try container.decodeIfPresent([Mode].self, forKey: .modes) ?? []
            self.rowSpans = (try container.decodeIfPresent([RawSpan].self, forKey: .rowSpans) ?? [])
                .map { Span($0, styles: styles) }
            self.scrollbackSpans = (try container.decodeIfPresent([RawSpan].self, forKey: .scrollbackSpans) ?? [])
                .map { Span($0, styles: styles) }
            self.maxScrollbackRows = try container.decodeIfPresent(Int.self, forKey: .maxScrollbackRows)
            self.scrollbackRows = scrollbackRows
            self.theme = overrides.merged(into: themeRecord?.theme)
            self.historyRows = (try? container.decodeIfPresent(UInt64.self, forKey: .historyRows)) ?? nil
            self.rowSpaceRevision = (try? container.decodeIfPresent(UInt64.self, forKey: .rowSpaceRevision)) ?? nil
            self.themeUnchanged = try container.decodeIfPresent(Bool.self, forKey: .themeUnchanged) ?? false
            self.modesUnchanged = try container.decodeIfPresent(Bool.self, forKey: .modesUnchanged) ?? false
            self.scrollbackUnchanged = try container.decodeIfPresent(Bool.self, forKey: .scrollbackUnchanged) ?? false
            self.scrollbackSpansDelta = try container.decodeIfPresent(Bool.self, forKey: .scrollbackSpansDelta) ?? false
            self.scrollbackPushed = try container.decodeIfPresent(Int.self, forKey: .scrollbackPushed) ?? 0
            self.rowSpansDelta = try container.decodeIfPresent(Bool.self, forKey: .rowSpansDelta) ?? false
            self.dirtyRows = try container.decodeIfPresent([Int].self, forKey: .dirtyRows) ?? []
        }

        func resolve(previous: CmuxGrid?) throws -> CmuxGrid {
            let resolvedModes = modesUnchanged ? (previous?.modes ?? modes) : modes
            let resolvedTheme = themeUnchanged ? previous?.theme : theme
            let resolvedScrollback: [Span]
            if scrollbackUnchanged {
                resolvedScrollback = previous?.scrollbackSpans ?? scrollbackSpans
            } else if scrollbackSpansDelta {
                guard let previous else {
                    throw DecodingError.dataCorrupted(
                        .init(codingPath: [], debugDescription: "Received scrollback_spans_delta without previous grid"))
                }
                let kept = scrollbackRows - scrollbackPushed
                guard scrollbackPushed >= 0, kept >= 0, kept <= previous.scrollbackRows else {
                    throw DecodingError.dataCorrupted(
                        .init(codingPath: [], debugDescription: "Invalid scrollback_spans_delta window"))
                }
                let offset = previous.scrollbackRows - kept
                var merged: [Span] = []
                merged.reserveCapacity(previous.scrollbackSpans.count + scrollbackSpans.count)
                for span in previous.scrollbackSpans where span.row >= offset && span.row < previous.scrollbackRows {
                    var shifted = span
                    shifted.row -= offset
                    merged.append(shifted)
                }
                merged.append(contentsOf: scrollbackSpans)
                resolvedScrollback = merged
            } else {
                resolvedScrollback = scrollbackSpans
            }
            let resolvedRowSpans: [Span]
            if rowSpansDelta {
                guard let previous else {
                    throw DecodingError.dataCorrupted(
                        .init(codingPath: [], debugDescription: "Received row_spans_delta without previous grid"))
                }
                let dirtySet = Set(dirtyRows)
                var merged = previous.rowSpans.filter { !dirtySet.contains($0.row) && $0.row < rows }
                merged.append(contentsOf: rowSpans)
                merged.sort { lhs, rhs in
                    if lhs.row != rhs.row { return lhs.row < rhs.row }
                    return lhs.column < rhs.column
                }
                resolvedRowSpans = merged
            } else {
                resolvedRowSpans = rowSpans
            }
            var grid = CmuxGrid(
                surfaceID: surfaceID,
                renderEpoch: renderEpoch,
                columns: columns,
                rows: rows,
                isFull: isFull,
                activeScreen: activeScreen,
                cursor: cursor,
                modes: resolvedModes,
                rowSpans: resolvedRowSpans,
                scrollbackSpans: resolvedScrollback,
                scrollbackRows: scrollbackRows,
                theme: resolvedTheme,
                historyRows: historyRows,
                rowSpaceRevision: rowSpaceRevision,
                anchor: anchor)
            grid.maxScrollbackRows = maxScrollbackRows
            grid.scrollbackUnchanged = scrollbackUnchanged && previous != nil
            grid.carryOpeningHistory(from: previous)
            guard grid.isPaintable else {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: [],
                        debugDescription: "\(columns)x\(rows) with \(scrollbackRows) history rows is out of range"))
            }
            return grid
        }
    }

    private enum Keys: String, CodingKey {
        case format, columns, rows, cursor, full, styles, modes
        case surfaceID = "surface_id"
        case anchor
        case renderEpoch = "render_epoch"
        case activeScreen = "active_screen"
        case rowSpans = "row_spans"
        case scrollbackSpans = "scrollback_spans"
        case scrollbackRows = "scrollback_rows"
        case terminalTheme = "terminal_theme"
        case terminalForeground = "terminal_foreground"
        case terminalBackground = "terminal_background"
        case terminalCursorColor = "terminal_cursor_color"
        case historyRows = "history_rows"
        case rowSpaceRevision = "row_space_revision"
        case themeUnchanged = "theme_unchanged"
        case modesUnchanged = "modes_unchanged"
        case maxScrollbackRows = "max_scrollback_rows"
        case scrollbackUnchanged = "scrollback_unchanged"
        case scrollbackSpansDelta = "scrollback_spans_delta"
        case scrollbackPushed = "scrollback_pushed"
        case rowSpansDelta = "row_spans_delta"
        case dirtyRows = "dirty_rows"
    }

    /// Dynamic color overrides the program set (OSC 10, 11 and 12) win over the
    /// theme's own defaults.
    private struct ColorOverrides {
        var foreground: RGB?
        var background: RGB?
        var cursor: RGB?

        init(container: KeyedDecodingContainer<Keys>) throws {
            foreground = RGB(hex: try container.decodeIfPresent(String.self, forKey: .terminalForeground))
            background = RGB(hex: try container.decodeIfPresent(String.self, forKey: .terminalBackground))
            cursor = RGB(hex: try container.decodeIfPresent(String.self, forKey: .terminalCursorColor))
        }

        func merged(into theme: Theme?) -> Theme? {
            guard theme != nil || foreground != nil || background != nil || cursor != nil else { return nil }
            var merged = theme ?? Theme(foreground: nil, background: nil, cursor: nil, palette: [])
            merged.foreground = foreground ?? merged.foreground
            merged.background = background ?? merged.background
            merged.cursor = cursor ?? merged.cursor
            return merged
        }
    }

    private struct ThemeRecord: Decodable {
        var theme: Theme

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            theme = Theme(
                foreground: RGB(hex: try container.decodeIfPresent(String.self, forKey: .foreground)),
                background: RGB(hex: try container.decodeIfPresent(String.self, forKey: .background)),
                cursor: RGB(hex: try container.decodeIfPresent(String.self, forKey: .cursor)),
                palette: (try container.decodeIfPresent([String].self, forKey: .palette) ?? []).map {
                    RGB(hex: $0) ?? RGB(0, 0, 0)
                })
        }

        private enum Keys: String, CodingKey { case foreground, background, cursor, palette }
    }

    private struct StyleRecord: Decodable {
        var id: Int
        var style: Style

        init(from decoder: any Decoder) throws {
            let raw = try RawStyle(from: decoder)
            id = raw.id
            style = Style(raw: raw)
        }
    }

    fileprivate struct RawSpan: Decodable {
        var row: Int
        var column: Int
        var text: String
        var styleID: Int
        var cellWidth: Int?

        private enum Keys: String, CodingKey {
            case row, column, text
            case styleID = "style_id"
            case cellWidth = "cell_width"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            row = try container.decode(Int.self, forKey: .row)
            column = try container.decode(Int.self, forKey: .column)
            text = try container.decode(String.self, forKey: .text)
            styleID = try container.decodeIfPresent(Int.self, forKey: .styleID) ?? 0
            cellWidth = try container.decodeIfPresent(Int.self, forKey: .cellWidth)
        }
    }

    fileprivate struct RawStyle: Decodable {
        var id: Int
        var foreground: String?
        var background: String?
        var foregroundSource: String?
        var backgroundSource: String?
        var foregroundPaletteIndex: Int?
        var backgroundPaletteIndex: Int?
        var bold: Bool?
        var faint: Bool?
        var italic: Bool?
        var underline: Bool?
        var blink: Bool?
        var inverse: Bool?
        var invisible: Bool?
        var strikethrough: Bool?
        var overline: Bool?

        private enum Keys: String, CodingKey {
            case id, foreground, background, bold, faint, italic, underline, blink, inverse, invisible
            case strikethrough, overline
            case foregroundSource = "foreground_source"
            case backgroundSource = "background_source"
            case foregroundPaletteIndex = "foreground_palette_index"
            case backgroundPaletteIndex = "background_palette_index"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            id = try container.decodeIfPresent(Int.self, forKey: .id) ?? 0
            foreground = try container.decodeIfPresent(String.self, forKey: .foreground)
            background = try container.decodeIfPresent(String.self, forKey: .background)
            foregroundSource = try container.decodeIfPresent(String.self, forKey: .foregroundSource)
            backgroundSource = try container.decodeIfPresent(String.self, forKey: .backgroundSource)
            foregroundPaletteIndex = try container.decodeIfPresent(Int.self, forKey: .foregroundPaletteIndex)
            backgroundPaletteIndex = try container.decodeIfPresent(Int.self, forKey: .backgroundPaletteIndex)
            bold = try container.decodeIfPresent(Bool.self, forKey: .bold)
            faint = try container.decodeIfPresent(Bool.self, forKey: .faint)
            italic = try container.decodeIfPresent(Bool.self, forKey: .italic)
            underline = try container.decodeIfPresent(Bool.self, forKey: .underline)
            blink = try container.decodeIfPresent(Bool.self, forKey: .blink)
            inverse = try container.decodeIfPresent(Bool.self, forKey: .inverse)
            invisible = try container.decodeIfPresent(Bool.self, forKey: .invisible)
            strikethrough = try container.decodeIfPresent(Bool.self, forKey: .strikethrough)
            overline = try container.decodeIfPresent(Bool.self, forKey: .overline)
        }
    }
}

/// The `mobile.terminal.replay` result as far as painting needs it. A pane
/// just created replies without a grid, and a grid that fails to decode is
/// the same as none: the caller keeps what it painted.
struct CmuxReplayResult: Sendable, Equatable, Decodable {
    var renderGrid: CmuxGrid?

    init(renderGrid: CmuxGrid?) {
        self.renderGrid = renderGrid
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        renderGrid = try? container.decodeIfPresent(CmuxGrid.self, forKey: .renderGrid)
    }

    private enum Keys: String, CodingKey { case renderGrid = "render_grid" }
}
