import Foundation
import Synchronization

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
    var rowSpans: [Span] {
        didSet { scrollbackProvenance.rowSpansSorted = false }
    }
    var scrollbackSpans: [Span] {
        didSet {
            let rowSorted = scrollbackProvenance.rowSpansSorted
            scrollbackProvenance = ScrollbackProvenance(rowSpansSorted: rowSorted)
        }
    }
    var scrollbackRows: Int {
        didSet {
            let rowSorted = scrollbackProvenance.rowSpansSorted
            scrollbackProvenance = ScrollbackProvenance(rowSpansSorted: rowSorted)
        }
    }
    private(set) var scrollbackUnchanged = false
    private(set) var maxScrollbackRows: Int?
    private(set) var openingHistory: OpeningHistory?
    private(set) var scrollbackProvenance = ScrollbackProvenance()

    private static let nextScrollbackID = Atomic<UInt64>(1)

    private static func allocateScrollbackID() -> UInt64 {
        nextScrollbackID.wrappingAdd(1, ordering: .relaxed).oldValue
    }

    /// Lightweight identity and delta-derivation metadata for O(1) scrollback
    /// shift verification in `carryOpeningHistory` and `CmuxGridEncoder`.
    /// Excluded from `CmuxGrid` equality so value semantics stay unchanged.
    struct ScrollbackProvenance: Sendable, Equatable {
        var id: UInt64
        var parentID: UInt64
        var parentRows: Int
        var dropped: Int
        var kept: Int
        var isSortedInBounds: Bool
        var rowSpansSorted: Bool

        init(
            id: UInt64 = CmuxGrid.allocateScrollbackID(),
            parentID: UInt64 = 0,
            parentRows: Int = 0,
            dropped: Int = 0,
            kept: Int = 0,
            isSortedInBounds: Bool = false,
            rowSpansSorted: Bool = false
        ) {
            self.id = id
            self.parentID = parentID
            self.parentRows = parentRows
            self.dropped = dropped
            self.kept = kept
            self.isSortedInBounds = isSortedInBounds
            self.rowSpansSorted = rowSpansSorted
        }

        static func == (lhs: Self, rhs: Self) -> Bool { true }
    }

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

    /// Exact scrollback row count that `includingOpeningHistory` would produce,
    /// computed in O(1) without filtering or copying scrollback spans.
    var hydratedScrollbackRows: Int {
        guard let seed = openingHistory else { return scrollbackRows }
        let pushed = Self.growth(from: seed.total, to: historyRows) ?? 0
        let prefix = seed.rows - (scrollbackRows - pushed)
        guard prefix > 0, prefix <= seed.rows, prefix <= Limits.history - scrollbackRows else {
            return scrollbackRows
        }
        return scrollbackRows + prefix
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
        if scrollbackProvenance.parentID != 0,
           scrollbackProvenance.parentID == previous.scrollbackProvenance.id,
           scrollbackProvenance.parentRows == previous.scrollbackRows,
           scrollbackProvenance.dropped == offset,
           scrollbackProvenance.kept == kept
        {
            openingHistory = seed
            return
        }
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

    /// The first grid row a terminal of `localRows` shows: the bottom rows,
    /// moved up when the cursor sits above them.
    static func firstRow(gridRows: Int, localRows: Int, cursorRow: Int?) -> Int {
        guard localRows < gridRows else { return 0 }
        let bottom = gridRows - localRows
        guard let cursorRow else { return bottom }
        return min(bottom, max(0, cursorRow))
    }

    /// Replaces Kitty graphics Unicode placeholder clusters (`U+10EEEE` plus any
    /// trailing combining diacritics in the same grapheme cluster) with spaces,
    /// preserving column alignment. Returns `text` unchanged with zero allocations
    /// when it does not contain `U+10EEEE`.
    static func strippingKittyPlaceholders(_ text: String, width: Int? = nil) -> String {
        guard text.utf8.contains(0xF4),
              text.unicodeScalars.contains(where: { $0.value == 0x10EEEE })
        else {
            return text
        }
        if let width, width > 0, text.allSatisfy({ $0.unicodeScalars.contains(where: { $0.value == 0x10EEEE }) }) {
            return String(repeating: " ", count: width)
        }
        var result = ""
        result.reserveCapacity(text.count)
        for cluster in text {
            if cluster.unicodeScalars.contains(where: { $0.value == 0x10EEEE }) {
                result.append(String(repeating: " ", count: max(1, CmuxCellWidth.of(cluster))))
            } else {
                result.append(cluster)
            }
        }
        return result
    }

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
        let wire = try WireJSONReader.parseWireFrame(from: data)
        return try wire.resolve(previous: previous)
    }

    static func decodeWireEnvelope(from line: Data, previous: CmuxGrid?) throws -> CmuxGrid {
        let wire = try WireJSONReader.parseWireEnvelope(from: line)
        return try wire.resolve(previous: previous)
    }

    private struct WireFrame {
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
        let rowSpansSorted: Bool
        let scrollbackSpans: [Span]
        let scrollbackSortedInBounds: Bool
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

        private static func firstSpanIndex(in spans: [Span], rowAtLeast target: Int) -> Int {
            spans.withUnsafeBufferPointer { buf in
                var lo = 0
                var hi = buf.count
                while lo < hi {
                    let mid = lo &+ ((hi &- lo) &>> 1)
                    if buf[mid].row < target {
                        lo = mid &+ 1
                    } else {
                        hi = mid
                    }
                }
                return lo
            }
        }

        func resolve(previous: CmuxGrid?) throws -> CmuxGrid {
            let resolvedModes = modesUnchanged ? (previous?.modes ?? modes) : modes
            let resolvedTheme = themeUnchanged ? previous?.theme : theme
            let resolvedScrollback: [Span]
            var provenance: ScrollbackProvenance
            if scrollbackUnchanged {
                if let previous {
                    resolvedScrollback = previous.scrollbackSpans
                    if scrollbackRows == previous.scrollbackRows {
                        provenance = ScrollbackProvenance(
                            id: previous.scrollbackProvenance.id,
                            parentID: previous.scrollbackProvenance.id,
                            parentRows: previous.scrollbackRows,
                            dropped: 0,
                            kept: previous.scrollbackRows,
                            isSortedInBounds: previous.scrollbackProvenance.isSortedInBounds,
                            rowSpansSorted: false)
                    } else {
                        provenance = ScrollbackProvenance()
                    }
                } else {
                    resolvedScrollback = scrollbackSpans
                    provenance = ScrollbackProvenance(isSortedInBounds: scrollbackSortedInBounds)
                }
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
                let mergedSortedInBounds: Bool
                if previous.scrollbackProvenance.isSortedInBounds {
                    if offset == 0 {
                        var merged = previous.scrollbackSpans
                        let keptSpanCount = merged.count
                        let prevLastRow = keptSpanCount > 0 ? merged[keptSpanCount - 1].row : 0
                        merged.append(contentsOf: scrollbackSpans)
                        resolvedScrollback = merged
                        mergedSortedInBounds = Self.tailSortedInBounds(
                            scrollbackSpans, startingAtLeast: prevLastRow, upperBound: scrollbackRows)
                    } else {
                        let prevSpans = previous.scrollbackSpans
                        let startIdx = Self.firstSpanIndex(in: prevSpans, rowAtLeast: offset)
                        let keptSpanCount = prevSpans.count - startIdx
                        var merged: [Span] = []
                        merged.reserveCapacity(keptSpanCount + scrollbackSpans.count)
                        if keptSpanCount > 0 {
                            merged.append(contentsOf: prevSpans[startIdx..<prevSpans.count])
                            merged.withUnsafeMutableBufferPointer { buf in
                                for i in 0..<keptSpanCount {
                                    buf[i].row &-= offset
                                }
                            }
                        }
                        let prevLastRow = keptSpanCount > 0 ? merged[keptSpanCount - 1].row : 0
                        merged.append(contentsOf: scrollbackSpans)
                        resolvedScrollback = merged
                        mergedSortedInBounds = Self.tailSortedInBounds(
                            scrollbackSpans, startingAtLeast: prevLastRow, upperBound: scrollbackRows)
                    }
                } else {
                    var merged: [Span] = []
                    merged.reserveCapacity(previous.scrollbackSpans.count + scrollbackSpans.count)
                    for span in previous.scrollbackSpans where span.row >= offset && span.row < previous.scrollbackRows {
                        var shifted = span
                        shifted.row -= offset
                        merged.append(shifted)
                    }
                    merged.append(contentsOf: scrollbackSpans)
                    resolvedScrollback = merged
                    mergedSortedInBounds = false
                }
                let allAppendedAtOrAfterKept = scrollbackSpans.allSatisfy { $0.row >= kept }
                if allAppendedAtOrAfterKept {
                    provenance = ScrollbackProvenance(
                        parentID: previous.scrollbackProvenance.id,
                        parentRows: previous.scrollbackRows,
                        dropped: offset,
                        kept: kept,
                        isSortedInBounds: mergedSortedInBounds,
                        rowSpansSorted: false)
                } else {
                    provenance = ScrollbackProvenance(isSortedInBounds: mergedSortedInBounds)
                }
            } else {
                resolvedScrollback = scrollbackSpans
                provenance = ScrollbackProvenance(isSortedInBounds: scrollbackSortedInBounds)
            }

            let resolvedRowSpans: [Span]
            let resolvedRowSpansSorted: Bool
            if rowSpansDelta {
                guard let previous else {
                    throw DecodingError.dataCorrupted(
                        .init(codingPath: [], debugDescription: "Received row_spans_delta without previous grid"))
                }
                var dirtyMask: UInt64 = 0
                var dirtyFlags: [Bool] = []
                var hasNegativeDirty = false
                if rows <= 64 {
                    for r in dirtyRows {
                        if r >= 0 && r < rows {
                            dirtyMask |= (1 &<< UInt64(r))
                        } else if r < 0 {
                            hasNegativeDirty = true
                        }
                    }
                } else {
                    dirtyFlags = [Bool](repeating: false, count: rows)
                    for r in dirtyRows {
                        if r >= 0 && r < rows {
                            dirtyFlags[r] = true
                        } else if r < 0 {
                            hasNegativeDirty = true
                        }
                    }
                }

                @inline(__always)
                func isKeptPrevious(_ row: Int) -> Bool {
                    if row >= rows { return false }
                    if row >= 0 {
                        if rows <= 64 {
                            return (dirtyMask & (1 &<< UInt64(row))) == 0
                        }
                        return !dirtyFlags[row]
                    }
                    return !hasNegativeDirty || !dirtyRows.contains(row)
                }

                if previous.scrollbackProvenance.rowSpansSorted {
                    let deltaSpans: [Span]
                    if rowSpansSorted {
                        deltaSpans = rowSpans
                    } else {
                        deltaSpans = rowSpans.sorted { lhs, rhs in
                            if lhs.row != rhs.row { return lhs.row < rhs.row }
                            return lhs.column < rhs.column
                        }
                    }
                    let prevSpans = previous.rowSpans
                    var merged: [Span] = []
                    merged.reserveCapacity(prevSpans.count + deltaSpans.count)
                    var pi = 0
                    let pCount = prevSpans.count
                    var di = 0
                    let dCount = deltaSpans.count
                    while pi < pCount {
                        let p = prevSpans[pi]
                        if !isKeptPrevious(p.row) {
                            pi += 1
                            continue
                        }
                        while di < dCount {
                            let d = deltaSpans[di]
                            if d.row < p.row || (d.row == p.row && d.column < p.column) {
                                merged.append(d)
                                di += 1
                            } else {
                                break
                            }
                        }
                        merged.append(p)
                        pi += 1
                    }
                    while di < dCount {
                        merged.append(deltaSpans[di])
                        di += 1
                    }
                    resolvedRowSpans = merged
                } else {
                    var merged: [Span] = []
                    merged.reserveCapacity(previous.rowSpans.count + rowSpans.count)
                    for span in previous.rowSpans where isKeptPrevious(span.row) {
                        merged.append(span)
                    }
                    merged.append(contentsOf: rowSpans)
                    merged.sort { lhs, rhs in
                        if lhs.row != rhs.row { return lhs.row < rhs.row }
                        return lhs.column < rhs.column
                    }
                    resolvedRowSpans = merged
                }
                resolvedRowSpansSorted = true
            } else {
                resolvedRowSpans = rowSpans
                resolvedRowSpansSorted = rowSpansSorted
            }

            provenance.rowSpansSorted = resolvedRowSpansSorted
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
            grid.scrollbackProvenance = provenance
            grid.carryOpeningHistory(from: previous)
            guard grid.isPaintable else {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: [],
                        debugDescription: "\(columns)x\(rows) with \(scrollbackRows) history rows is out of range"))
            }
            return grid
        }

        private static func tailSortedInBounds(_ spans: [Span], startingAtLeast minRow: Int, upperBound: Int) -> Bool {
            var lastRow = minRow
            for span in spans {
                if span.row < lastRow || span.row < 0 || span.row >= upperBound {
                    return false
                }
                lastRow = span.row
            }
            return true
        }
    }

    private struct StyleTable {
        private var fast: [Style?] = []
        private var overflow: [Int: Style] = [:]

        mutating func insertIfAbsent(id: Int, style: Style) {
            if id >= 0 && id < 256 {
                if fast.count <= id {
                    fast.append(contentsOf: repeatElement(nil, count: id + 1 - fast.count))
                }
                if fast[id] == nil {
                    fast[id] = style
                }
            } else if overflow[id] == nil {
                overflow[id] = style
            }
        }

        @inline(__always)
        func lookup(_ id: Int) -> Style {
            if id >= 0 && id < fast.count {
                return fast[id] ?? .default
            }
            if id >= 256 || id < 0 {
                return overflow[id] ?? .default
            }
            return .default
        }
    }

    /// Direct UTF-8 JSON reader for `cmux.render-grid.v1` wire frames and
    /// envelopes: avoids `JSONDecoder` reflection, ObjC bridging, and
    /// intermediate `RawSpan` / key `String` allocations across 6,000+ spans.
    private struct WireJSONReader {
        private static let maxDepth = 64

        let base: UnsafePointer<UInt8>
        let count: Int
        var pos: Int = 0
        var depth: Int = 0

        private enum KeySlice {
            case unescaped(start: Int, length: Int)
            case escaped(String)
        }

        private static func corrupt(_ message: String) -> DecodingError {
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: message))
        }

        private func corrupt(_ message: String) -> DecodingError {
            Self.corrupt(message)
        }

        static func parseWireFrame(from data: Data) throws -> WireFrame {
            try data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                    throw corrupt("Empty render grid JSON")
                }
                var reader = WireJSONReader(base: ptr, count: raw.count)
                let frame = try reader.readWireFrame()
                reader.skipWS()
                guard reader.pos == reader.count else {
                    throw corrupt("Trailing bytes after render grid JSON")
                }
                return frame
            }
        }

        static func parseWireEnvelope(from data: Data) throws -> WireFrame {
            try data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                    throw corrupt("Empty render grid envelope JSON")
                }
                var reader = WireJSONReader(base: ptr, count: raw.count)
                let frame = try reader.readWireEnvelope()
                reader.skipWS()
                guard reader.pos == reader.count else {
                    throw corrupt("Trailing bytes after render grid envelope JSON")
                }
                return frame
            }
        }

        @inline(__always)
        private mutating func skipWS() {
            while pos < count {
                let b = base[pos]
                if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 {
                    pos += 1
                } else {
                    break
                }
            }
        }

        @inline(__always)
        private mutating func expectByte(_ expected: UInt8) throws {
            skipWS()
            guard pos < count, base[pos] == expected else {
                throw corrupt("Unexpected byte in render grid JSON")
            }
            pos += 1
        }

        @inline(__always)
        private mutating func expectColon() throws {
            skipWS()
            guard pos < count, base[pos] == 0x3A else {
                throw corrupt("Expected ':' in render grid JSON")
            }
            pos += 1
        }

        @inline(__always)
        private mutating func consumeNullIfPresent() -> Bool {
            skipWS()
            guard pos + 4 <= count,
                  base[pos] == 0x6E, base[pos + 1] == 0x75, base[pos + 2] == 0x6C, base[pos + 3] == 0x6C
            else { return false }
            pos += 4
            return true
        }

        @inline(__always)
        private func sliceEquals(_ start: Int, _ length: Int, _ literal: StaticString) -> Bool {
            literal.withUTF8Buffer { lit in
                guard length == lit.count else { return false }
                guard length > 0, let litBase = lit.baseAddress else { return true }
                return memcmp(base.advanced(by: start), litBase, length) == 0
            }
        }

        @inline(__always)
        private func keyEquals(_ key: KeySlice, _ literal: StaticString) -> Bool {
            switch key {
            case .unescaped(let start, let length):
                return sliceEquals(start, length, literal)
            case .escaped(let string):
                return literal.withUTF8Buffer { lit in string.utf8.elementsEqual(lit) }
            }
        }

        private mutating func readWireEnvelope() throws -> WireFrame {
            try expectByte(0x7B) // '{'
            skipWS()
            guard pos < count else { throw corrupt("Unterminated envelope object") }
            if base[pos] == 0x7D {
                pos += 1
                throw corrupt("Missing grid field in envelope")
            }
            var grid: WireFrame?
            while true {
                let key = try readKeySlice()
                try expectColon()
                if keyEquals(key, "grid") {
                    grid = try readWireFrame()
                } else {
                    try skipValue()
                }
                skipWS()
                guard pos < count else { throw corrupt("Unterminated envelope object") }
                let sep = base[pos]
                if sep == 0x2C { // ','
                    pos += 1
                } else if sep == 0x7D { // '}'
                    pos += 1
                    break
                } else {
                    throw corrupt("Expected ',' or '}' in envelope")
                }
            }
            guard let grid else {
                throw corrupt("Missing grid field in envelope")
            }
            return grid
        }

        private mutating func readWireFrame() throws -> WireFrame {
            try expectByte(0x7B) // '{'
            skipWS()
            guard pos < count else { throw corrupt("Unterminated render grid object") }
            if base[pos] == 0x7D {
                pos += 1
                throw corrupt("Missing required render grid fields")
            }

            var format: String?
            var columns: Int?
            var rows: Int?
            var surfaceID = ""
            var anchor: String?
            var renderEpoch = ""
            var isFull = true
            var activeScreen: Screen = .primary
            var cursor: Cursor?
            var modes: [Mode] = []
            var styles = StyleTable()
            var sawStyles = false
            var rowSpans: [Span] = []
            var rowSpanStyleIDs: [Int]?
            var rowSpansSorted = true
            var scrollbackSpans: [Span] = []
            var scrollbackSpanStyleIDs: [Int]?
            var scrollbackSortedNonDecreasing = true
            var scrollbackMinRow = Int.max
            var scrollbackMaxRow = Int.min
            var scrollbackRows = 0
            var maxScrollbackRows: Int?
            var themeRecord: Theme?
            var overrideForeground: RGB?
            var overrideBackground: RGB?
            var overrideCursor: RGB?
            var historyRows: UInt64?
            var rowSpaceRevision: UInt64?
            var themeUnchanged = false
            var modesUnchanged = false
            var scrollbackUnchanged = false
            var scrollbackSpansDelta = false
            var scrollbackPushed = 0
            var rowSpansDelta = false
            var dirtyRows: [Int] = []

            while true {
                let key = try readKeySlice()
                try expectColon()
                let keyLen: Int
                switch key {
                case .unescaped(_, let l): keyLen = l
                case .escaped(let s): keyLen = s.utf8.count
                }

                switch keyLen {
                case 4:
                    if keyEquals(key, "rows") {
                        rows = try readInt()
                    } else if keyEquals(key, "full") {
                        isFull = consumeNullIfPresent() ? true : try readBool()
                    } else {
                        try skipValue()
                    }
                case 5:
                    if keyEquals(key, "modes") {
                        modes = consumeNullIfPresent() ? [] : try readModes()
                    } else {
                        try skipValue()
                    }
                case 6:
                    if keyEquals(key, "format") {
                        format = try readString()
                    } else if keyEquals(key, "cursor") {
                        cursor = consumeNullIfPresent() ? nil : try readCursor()
                    } else if keyEquals(key, "styles") {
                        styles = consumeNullIfPresent() ? StyleTable() : try readStyles()
                        sawStyles = true
                    } else if keyEquals(key, "anchor") {
                        anchor = consumeNullIfPresent() ? nil : try readString()
                    } else {
                        try skipValue()
                    }
                case 7:
                    if keyEquals(key, "columns") {
                        columns = try readInt()
                    } else {
                        try skipValue()
                    }
                case 9:
                    if keyEquals(key, "row_spans") {
                        if consumeNullIfPresent() {
                            rowSpans = []
                            rowSpanStyleIDs = nil
                            rowSpansSorted = true
                        } else {
                            let parsed = try readSpans(
                                styles: styles,
                                resolveStyles: sawStyles,
                                capacityHint: min((count - pos) / 64, 512),
                                trackRowColumnOrder: true)
                            rowSpans = parsed.spans
                            rowSpanStyleIDs = parsed.deferredStyleIDs
                            rowSpansSorted = parsed.sortedByRowColumn
                        }
                    } else {
                        try skipValue()
                    }
                case 10:
                    if keyEquals(key, "surface_id") {
                        surfaceID = consumeNullIfPresent() ? "" : try readString()
                    } else if keyEquals(key, "dirty_rows") {
                        dirtyRows = consumeNullIfPresent() ? [] : try readIntArray()
                    } else {
                        try skipValue()
                    }
                case 12:
                    if keyEquals(key, "render_epoch") {
                        renderEpoch = consumeNullIfPresent() ? "" : try readString()
                    } else if keyEquals(key, "history_rows") {
                        historyRows = try readOptionalUInt64Lossy()
                    } else {
                        try skipValue()
                    }
                case 13:
                    if keyEquals(key, "active_screen") {
                        activeScreen = consumeNullIfPresent() ? .primary : try readScreen()
                    } else {
                        try skipValue()
                    }
                case 14:
                    if keyEquals(key, "terminal_theme") {
                        themeRecord = consumeNullIfPresent() ? nil : try readTheme()
                    } else {
                        try skipValue()
                    }
                case 15:
                    if keyEquals(key, "scrollback_rows") {
                        scrollbackRows = consumeNullIfPresent() ? 0 : try readInt()
                    } else if keyEquals(key, "theme_unchanged") {
                        themeUnchanged = consumeNullIfPresent() ? false : try readBool()
                    } else if keyEquals(key, "modes_unchanged") {
                        modesUnchanged = consumeNullIfPresent() ? false : try readBool()
                    } else if keyEquals(key, "row_spans_delta") {
                        rowSpansDelta = consumeNullIfPresent() ? false : try readBool()
                    } else {
                        try skipValue()
                    }
                case 16:
                    if keyEquals(key, "scrollback_spans") {
                        if consumeNullIfPresent() {
                            scrollbackSpans = []
                            scrollbackSpanStyleIDs = nil
                            scrollbackSortedNonDecreasing = true
                            scrollbackMinRow = Int.max
                            scrollbackMaxRow = Int.min
                        } else {
                            let parsed = try readSpans(
                                styles: styles,
                                resolveStyles: sawStyles,
                                capacityHint: (count - pos) >= 512 ? min((count - pos) / 64, 16_384) : 0,
                                trackRowColumnOrder: false)
                            scrollbackSpans = parsed.spans
                            scrollbackSpanStyleIDs = parsed.deferredStyleIDs
                            scrollbackSortedNonDecreasing = parsed.sortedByRow
                            scrollbackMinRow = parsed.minRow
                            scrollbackMaxRow = parsed.maxRow
                        }
                    } else {
                        try skipValue()
                    }
                case 17:
                    if keyEquals(key, "scrollback_pushed") {
                        scrollbackPushed = consumeNullIfPresent() ? 0 : try readInt()
                    } else {
                        try skipValue()
                    }
                case 18:
                    if keyEquals(key, "row_space_revision") {
                        rowSpaceRevision = try readOptionalUInt64Lossy()
                    } else {
                        try skipValue()
                    }
                case 19:
                    if keyEquals(key, "max_scrollback_rows") {
                        maxScrollbackRows = consumeNullIfPresent() ? nil : try readInt()
                    } else if keyEquals(key, "terminal_foreground") {
                        overrideForeground = try readOptionalRGBHex()
                    } else if keyEquals(key, "terminal_background") {
                        overrideBackground = try readOptionalRGBHex()
                    } else {
                        try skipValue()
                    }
                case 20:
                    if keyEquals(key, "scrollback_unchanged") {
                        scrollbackUnchanged = consumeNullIfPresent() ? false : try readBool()
                    } else {
                        try skipValue()
                    }
                case 21:
                    if keyEquals(key, "terminal_cursor_color") {
                        overrideCursor = try readOptionalRGBHex()
                    } else {
                        try skipValue()
                    }
                case 22:
                    if keyEquals(key, "scrollback_spans_delta") {
                        scrollbackSpansDelta = consumeNullIfPresent() ? false : try readBool()
                    } else {
                        try skipValue()
                    }
                default:
                    try skipValue()
                }

                skipWS()
                guard pos < count else { throw corrupt("Unterminated render grid object") }
                let sep = base[pos]
                if sep == 0x2C { // ','
                    pos += 1
                } else if sep == 0x7D { // '}'
                    pos += 1
                    break
                } else {
                    throw corrupt("Expected ',' or '}' in render grid object")
                }
            }

            guard let format else {
                throw corrupt("Missing format in render grid")
            }
            guard format == CmuxGrid.format else {
                throw corrupt("Unknown render grid format \(format)")
            }
            guard let columns, let rows else {
                throw corrupt("Missing columns or rows in render grid")
            }
            guard Size(columns: columns, rows: rows).isWithinLimits,
                  (0...Limits.history).contains(scrollbackRows)
            else {
                throw corrupt("\(columns)x\(rows) with \(scrollbackRows) history rows is out of range")
            }

            if sawStyles {
                if let ids = rowSpanStyleIDs {
                    for i in rowSpans.indices {
                        rowSpans[i].style = styles.lookup(ids[i])
                    }
                }
                if let ids = scrollbackSpanStyleIDs {
                    for i in scrollbackSpans.indices {
                        scrollbackSpans[i].style = styles.lookup(ids[i])
                    }
                }
            }

            let overrides = ColorOverrides(
                foreground: overrideForeground,
                background: overrideBackground,
                cursor: overrideCursor)
            let scrollbackSortedInBounds =
                scrollbackSpans.isEmpty
                || (scrollbackSortedNonDecreasing && scrollbackMinRow >= 0 && scrollbackMaxRow < scrollbackRows)

            return WireFrame(
                surfaceID: surfaceID,
                anchor: anchor,
                renderEpoch: renderEpoch,
                columns: columns,
                rows: rows,
                isFull: isFull,
                activeScreen: activeScreen,
                cursor: cursor,
                modes: modes,
                rowSpans: rowSpans,
                rowSpansSorted: rowSpansSorted,
                scrollbackSpans: scrollbackSpans,
                scrollbackSortedInBounds: scrollbackSortedInBounds,
                scrollbackRows: scrollbackRows,
                maxScrollbackRows: maxScrollbackRows,
                theme: overrides.merged(into: themeRecord),
                historyRows: historyRows,
                rowSpaceRevision: rowSpaceRevision,
                themeUnchanged: themeUnchanged,
                modesUnchanged: modesUnchanged,
                scrollbackUnchanged: scrollbackUnchanged,
                scrollbackSpansDelta: scrollbackSpansDelta,
                scrollbackPushed: scrollbackPushed,
                rowSpansDelta: rowSpansDelta,
                dirtyRows: dirtyRows)
        }

        private struct ParsedSpans {
            var spans: [Span]
            var deferredStyleIDs: [Int]?
            var sortedByRowColumn: Bool
            var sortedByRow: Bool
            var minRow: Int
            var maxRow: Int
        }

        private mutating func readSpans(
            styles: StyleTable,
            resolveStyles: Bool,
            capacityHint: Int,
            trackRowColumnOrder: Bool
        ) throws -> ParsedSpans {
            try expectByte(0x5B) // '['
            skipWS()
            guard pos < count else { throw corrupt("Unterminated spans array") }
            if base[pos] == 0x5D {
                pos += 1
                return ParsedSpans(
                    spans: [], deferredStyleIDs: nil, sortedByRowColumn: true, sortedByRow: true,
                    minRow: Int.max, maxRow: Int.min)
            }

            var spans: [Span] = []
            if capacityHint > 0 { spans.reserveCapacity(capacityHint) }
            var deferredIDs: [Int]? = resolveStyles ? nil : []
            if !resolveStyles, capacityHint > 0 { deferredIDs?.reserveCapacity(capacityHint) }

            var sortedByRowColumn = true
            var sortedByRow = true
            var hasPrev = false
            var prevRow = 0
            var prevCol = 0
            var minRow = Int.max
            var maxRow = Int.min

            while true {
                try expectByte(0x7B) // '{'
                skipWS()
                guard pos < count else { throw corrupt("Unterminated span object") }
                if base[pos] == 0x7D {
                    pos += 1
                    throw corrupt("Missing required fields in span")
                }

                var row: Int?
                var column: Int?
                var text: String?
                var styleID = 0
                var cellWidth: Int?

                while true {
                    let key = try readKeySlice()
                    try expectColon()
                    switch key {
                    case .unescaped(let start, let length):
                        switch length {
                        case 3 where base[start] == 0x72 && base[start + 1] == 0x6F && base[start + 2] == 0x77:
                            row = try readInt()
                        case 4 where base[start] == 0x74 && base[start + 1] == 0x65 && base[start + 2] == 0x78 && base[start + 3] == 0x74:
                            text = try readString()
                        case 6 where sliceEquals(start, length, "column"):
                            column = try readInt()
                        case 8 where sliceEquals(start, length, "style_id"):
                            styleID = consumeNullIfPresent() ? 0 : try readInt()
                        case 10 where sliceEquals(start, length, "cell_width"):
                            cellWidth = consumeNullIfPresent() ? nil : try readInt()
                        default:
                            try skipValue()
                        }
                    case .escaped(let keyStr):
                        switch keyStr {
                        case "row":
                            row = try readInt()
                        case "text":
                            text = try readString()
                        case "column":
                            column = try readInt()
                        case "style_id":
                            styleID = consumeNullIfPresent() ? 0 : try readInt()
                        case "cell_width":
                            cellWidth = consumeNullIfPresent() ? nil : try readInt()
                        default:
                            try skipValue()
                        }
                    }

                    skipWS()
                    guard pos < count else { throw corrupt("Unterminated span object") }
                    let sep = base[pos]
                    if sep == 0x2C { // ','
                        pos += 1
                    } else if sep == 0x7D { // '}'
                        pos += 1
                        break
                    } else {
                        throw corrupt("Expected ',' or '}' in span object")
                    }
                }

                guard let r = row, let c = column, let t = text else {
                    throw corrupt("Missing required field in span")
                }
                if hasPrev {
                    if r < prevRow {
                        sortedByRow = false
                        sortedByRowColumn = false
                    } else if trackRowColumnOrder && r == prevRow && c < prevCol {
                        sortedByRowColumn = false
                    }
                }
                hasPrev = true
                prevRow = r
                prevCol = c
                if r < minRow { minRow = r }
                if r > maxRow { maxRow = r }

                let style = resolveStyles ? styles.lookup(styleID) : .default
                spans.append(Span(row: r, column: c, text: t, cellWidth: cellWidth, style: style))
                if !resolveStyles {
                    deferredIDs?.append(styleID)
                }

                skipWS()
                guard pos < count else { throw corrupt("Unterminated spans array") }
                let sep = base[pos]
                if sep == 0x2C { // ','
                    pos += 1
                } else if sep == 0x5D { // ']'
                    pos += 1
                    break
                } else {
                    throw corrupt("Expected ',' or ']' in spans array")
                }
            }

            return ParsedSpans(
                spans: spans,
                deferredStyleIDs: deferredIDs,
                sortedByRowColumn: sortedByRowColumn,
                sortedByRow: sortedByRow,
                minRow: minRow,
                maxRow: maxRow)
        }

        private mutating func readStyles() throws -> StyleTable {
            try expectByte(0x5B) // '['
            skipWS()
            guard pos < count else { throw corrupt("Unterminated styles array") }
            var table = StyleTable()
            if base[pos] == 0x5D {
                pos += 1
                return table
            }
            while true {
                let (id, style) = try readStyleRecord()
                table.insertIfAbsent(id: id, style: style)
                skipWS()
                guard pos < count else { throw corrupt("Unterminated styles array") }
                let sep = base[pos]
                if sep == 0x2C {
                    pos += 1
                } else if sep == 0x5D {
                    pos += 1
                    break
                } else {
                    throw corrupt("Expected ',' or ']' in styles array")
                }
            }
            return table
        }

        private mutating func readStyleRecord() throws -> (Int, Style) {
            try expectByte(0x7B) // '{'
            skipWS()
            guard pos < count else { throw corrupt("Unterminated style object") }
            if base[pos] == 0x7D {
                pos += 1
                return (0, .default)
            }

            var id = 0
            var fgRGB: RGB?
            var bgRGB: RGB?
            var fgSource: UInt8 = 0 // 0 = none/other, 1 = "default", 2 = "palette"
            var bgSource: UInt8 = 0
            var fgIndex: Int?
            var bgIndex: Int?
            var flags: Style.Flags = []

            @inline(__always)
            func applyFlag(_ flag: Style.Flags, _ value: Bool?) {
                if value == true {
                    flags.insert(flag)
                } else {
                    flags.remove(flag)
                }
            }

            while true {
                let key = try readKeySlice()
                try expectColon()
                let keyLen: Int
                switch key {
                case .unescaped(_, let l): keyLen = l
                case .escaped(let s): keyLen = s.utf8.count
                }

                switch keyLen {
                case 2:
                    if keyEquals(key, "id") {
                        id = consumeNullIfPresent() ? 0 : try readInt()
                    } else {
                        try skipValue()
                    }
                case 4:
                    if keyEquals(key, "bold") {
                        applyFlag(.bold, consumeNullIfPresent() ? nil : try readBool())
                    } else {
                        try skipValue()
                    }
                case 5:
                    if keyEquals(key, "faint") {
                        applyFlag(.faint, consumeNullIfPresent() ? nil : try readBool())
                    } else if keyEquals(key, "blink") {
                        applyFlag(.blink, consumeNullIfPresent() ? nil : try readBool())
                    } else {
                        try skipValue()
                    }
                case 6:
                    if keyEquals(key, "italic") {
                        applyFlag(.italic, consumeNullIfPresent() ? nil : try readBool())
                    } else {
                        try skipValue()
                    }
                case 7:
                    if keyEquals(key, "inverse") {
                        applyFlag(.inverse, consumeNullIfPresent() ? nil : try readBool())
                    } else {
                        try skipValue()
                    }
                case 8:
                    if keyEquals(key, "overline") {
                        applyFlag(.overline, consumeNullIfPresent() ? nil : try readBool())
                    } else {
                        try skipValue()
                    }
                case 9:
                    if keyEquals(key, "underline") {
                        applyFlag(.underline, consumeNullIfPresent() ? nil : try readBool())
                    } else if keyEquals(key, "invisible") {
                        applyFlag(.invisible, consumeNullIfPresent() ? nil : try readBool())
                    } else {
                        try skipValue()
                    }
                case 10:
                    if keyEquals(key, "foreground") {
                        fgRGB = try readOptionalRGBHex()
                    } else if keyEquals(key, "background") {
                        bgRGB = try readOptionalRGBHex()
                    } else {
                        try skipValue()
                    }
                case 13:
                    if keyEquals(key, "strikethrough") {
                        applyFlag(.strikethrough, consumeNullIfPresent() ? nil : try readBool())
                    } else {
                        try skipValue()
                    }
                case 17:
                    if keyEquals(key, "foreground_source") {
                        fgSource = try readColorSource()
                    } else if keyEquals(key, "background_source") {
                        bgSource = try readColorSource()
                    } else {
                        try skipValue()
                    }
                case 24:
                    if keyEquals(key, "foreground_palette_index") {
                        fgIndex = consumeNullIfPresent() ? nil : try readInt()
                    } else if keyEquals(key, "background_palette_index") {
                        bgIndex = consumeNullIfPresent() ? nil : try readInt()
                    } else {
                        try skipValue()
                    }
                default:
                    try skipValue()
                }

                skipWS()
                guard pos < count else { throw corrupt("Unterminated style object") }
                let sep = base[pos]
                if sep == 0x2C {
                    pos += 1
                } else if sep == 0x7D {
                    pos += 1
                    break
                } else {
                    throw corrupt("Expected ',' or '}' in style object")
                }
            }

            let foreground: Style.Color
            if fgSource == 1 {
                foreground = .default
            } else if fgSource == 2, let idx = fgIndex, (0...255).contains(idx) {
                foreground = .palette(idx)
            } else if let fgRGB {
                foreground = .rgb(fgRGB)
            } else {
                foreground = .default
            }

            let background: Style.Color
            if bgSource == 1 {
                background = .default
            } else if bgSource == 2, let idx = bgIndex, (0...255).contains(idx) {
                background = .palette(idx)
            } else if let bgRGB {
                background = .rgb(bgRGB)
            } else {
                background = .default
            }

            return (id, Style(foreground: foreground, background: background, flags: flags))
        }

        private mutating func readColorSource() throws -> UInt8 {
            if consumeNullIfPresent() { return 0 }
            let slice = try readKeySlice()
            if keyEquals(slice, "default") { return 1 }
            if keyEquals(slice, "palette") { return 2 }
            return 0
        }

        private mutating func readModes() throws -> [Mode] {
            try expectByte(0x5B) // '['
            skipWS()
            guard pos < count else { throw corrupt("Unterminated modes array") }
            if base[pos] == 0x5D {
                pos += 1
                return []
            }
            var modes: [Mode] = []
            while true {
                try expectByte(0x7B) // '{'
                skipWS()
                guard pos < count else { throw corrupt("Unterminated mode object") }
                if base[pos] == 0x7D {
                    pos += 1
                    throw corrupt("Missing required fields in mode")
                }
                var code: Int?
                var ansi = false
                var on: Bool?
                while true {
                    let key = try readKeySlice()
                    try expectColon()
                    if keyEquals(key, "code") {
                        code = try readInt()
                    } else if keyEquals(key, "ansi") {
                        ansi = consumeNullIfPresent() ? false : try readBool()
                    } else if keyEquals(key, "on") {
                        on = try readBool()
                    } else {
                        try skipValue()
                    }
                    skipWS()
                    guard pos < count else { throw corrupt("Unterminated mode object") }
                    let sep = base[pos]
                    if sep == 0x2C {
                        pos += 1
                    } else if sep == 0x7D {
                        pos += 1
                        break
                    } else {
                        throw corrupt("Expected ',' or '}' in mode object")
                    }
                }
                guard let code, let on else {
                    throw corrupt("Missing code or on in mode")
                }
                modes.append(Mode(code: code, ansi: ansi, on: on))
                skipWS()
                guard pos < count else { throw corrupt("Unterminated modes array") }
                let sep = base[pos]
                if sep == 0x2C {
                    pos += 1
                } else if sep == 0x5D {
                    pos += 1
                    break
                } else {
                    throw corrupt("Expected ',' or ']' in modes array")
                }
            }
            return modes
        }

        private mutating func readCursor() throws -> Cursor {
            try expectByte(0x7B) // '{'
            skipWS()
            guard pos < count else { throw corrupt("Unterminated cursor object") }
            if base[pos] == 0x7D {
                pos += 1
                throw corrupt("Missing required fields in cursor")
            }
            var row: Int?
            var column: Int?
            var visible = true
            var shape: Cursor.Shape = .block
            var blinking = false
            while true {
                let key = try readKeySlice()
                try expectColon()
                if keyEquals(key, "row") {
                    row = try readInt()
                } else if keyEquals(key, "column") {
                    column = try readInt()
                } else if keyEquals(key, "visible") {
                    visible = consumeNullIfPresent() ? true : try readBool()
                } else if keyEquals(key, "style") {
                    if consumeNullIfPresent() {
                        shape = .block
                    } else {
                        let rawShape = try readKeySlice()
                        if keyEquals(rawShape, "block") {
                            shape = .block
                        } else if keyEquals(rawShape, "bar") {
                            shape = .bar
                        } else if keyEquals(rawShape, "underline") {
                            shape = .underline
                        } else if keyEquals(rawShape, "block_hollow") {
                            shape = .blockHollow
                        } else {
                            throw corrupt("Unknown cursor shape")
                        }
                    }
                } else if keyEquals(key, "blinking") {
                    blinking = consumeNullIfPresent() ? false : try readBool()
                } else {
                    try skipValue()
                }
                skipWS()
                guard pos < count else { throw corrupt("Unterminated cursor object") }
                let sep = base[pos]
                if sep == 0x2C {
                    pos += 1
                } else if sep == 0x7D {
                    pos += 1
                    break
                } else {
                    throw corrupt("Expected ',' or '}' in cursor object")
                }
            }
            guard let row, let column else {
                throw corrupt("Missing row or column in cursor")
            }
            return Cursor(row: row, column: column, visible: visible, shape: shape, blinking: blinking)
        }

        private mutating func readScreen() throws -> Screen {
            let raw = try readKeySlice()
            if keyEquals(raw, "primary") { return .primary }
            if keyEquals(raw, "alternate") { return .alternate }
            throw corrupt("Unknown active_screen value")
        }

        private mutating func readTheme() throws -> Theme {
            try expectByte(0x7B) // '{'
            skipWS()
            guard pos < count else { throw corrupt("Unterminated terminal_theme object") }
            if base[pos] == 0x7D {
                pos += 1
                return Theme(foreground: nil, background: nil, cursor: nil, palette: [])
            }
            var foreground: RGB?
            var background: RGB?
            var cursor: RGB?
            var palette: [RGB] = []
            while true {
                let key = try readKeySlice()
                try expectColon()
                if keyEquals(key, "foreground") {
                    foreground = try readOptionalRGBHex()
                } else if keyEquals(key, "background") {
                    background = try readOptionalRGBHex()
                } else if keyEquals(key, "cursor") {
                    cursor = try readOptionalRGBHex()
                } else if keyEquals(key, "palette") {
                    if consumeNullIfPresent() {
                        palette = []
                    } else {
                        try expectByte(0x5B) // '['
                        skipWS()
                        guard pos < count else { throw corrupt("Unterminated palette array") }
                        var entries: [RGB] = []
                        if base[pos] == 0x5D {
                            pos += 1
                        } else {
                            while true {
                                entries.append(try readPaletteRGBHex() ?? RGB(0, 0, 0))
                                skipWS()
                                guard pos < count else { throw corrupt("Unterminated palette array") }
                                let sep = base[pos]
                                if sep == 0x2C {
                                    pos += 1
                                } else if sep == 0x5D {
                                    pos += 1
                                    break
                                } else {
                                    throw corrupt("Expected ',' or ']' in palette array")
                                }
                            }
                        }
                        palette = entries
                    }
                } else {
                    try skipValue()
                }
                skipWS()
                guard pos < count else { throw corrupt("Unterminated terminal_theme object") }
                let sep = base[pos]
                if sep == 0x2C {
                    pos += 1
                } else if sep == 0x7D {
                    pos += 1
                    break
                } else {
                    throw corrupt("Expected ',' or '}' in terminal_theme object")
                }
            }
            return Theme(foreground: foreground, background: background, cursor: cursor, palette: palette)
        }

        private mutating func readIntArray() throws -> [Int] {
            try expectByte(0x5B) // '['
            skipWS()
            guard pos < count else { throw corrupt("Unterminated integer array") }
            if base[pos] == 0x5D {
                pos += 1
                return []
            }
            var values: [Int] = []
            while true {
                values.append(try readInt())
                skipWS()
                guard pos < count else { throw corrupt("Unterminated integer array") }
                let sep = base[pos]
                if sep == 0x2C {
                    pos += 1
                } else if sep == 0x5D {
                    pos += 1
                    break
                } else {
                    throw corrupt("Expected ',' or ']' in integer array")
                }
            }
            return values
        }

        private mutating func readOptionalRGBHex() throws -> RGB? {
            if consumeNullIfPresent() { return nil }
            return try readPaletteRGBHex()
        }

        private mutating func readPaletteRGBHex() throws -> RGB? {
            skipWS()
            guard pos < count, base[pos] == 0x22 else {
                throw corrupt("Expected string for RGB color")
            }
            let slice = try readKeySlice()
            switch slice {
            case .unescaped(let start, let length):
                return Self.parseRGBHex(ptr: base.advanced(by: start), len: length)
            case .escaped(let string):
                return RGB(hex: string)
            }
        }

        @inline(__always)
        private static func hexNibble(_ b: UInt8) -> UInt8? {
            if b >= 0x30 && b <= 0x39 { return b &- 0x30 }
            if b >= 0x41 && b <= 0x46 { return b &- 0x41 &+ 10 }
            if b >= 0x61 && b <= 0x66 { return b &- 0x61 &+ 10 }
            return nil
        }

        private static func parseRGBHex(ptr: UnsafePointer<UInt8>, len: Int) -> RGB? {
            var offset = 0
            var remaining = len
            if remaining > 0 && ptr[0] == 0x23 {
                offset = 1
                remaining -= 1
            }
            guard remaining == 6,
                  let r0 = hexNibble(ptr[offset]), let r1 = hexNibble(ptr[offset + 1]),
                  let g0 = hexNibble(ptr[offset + 2]), let g1 = hexNibble(ptr[offset + 3]),
                  let b0 = hexNibble(ptr[offset + 4]), let b1 = hexNibble(ptr[offset + 5])
            else { return nil }
            return RGB((r0 << 4) | r1, (g0 << 4) | g1, (b0 << 4) | b1)
        }

        private mutating func readBool() throws -> Bool {
            skipWS()
            guard pos < count else { throw corrupt("Expected boolean") }
            let b = base[pos]
            if b == 0x74 { // 't'
                guard pos + 4 <= count,
                      base[pos + 1] == 0x72, base[pos + 2] == 0x75, base[pos + 3] == 0x65
                else { throw corrupt("Invalid boolean literal") }
                pos += 4
                return true
            }
            if b == 0x66 { // 'f'
                guard pos + 5 <= count,
                      base[pos + 1] == 0x61, base[pos + 2] == 0x6C, base[pos + 3] == 0x73, base[pos + 4] == 0x65
                else { throw corrupt("Invalid boolean literal") }
                pos += 5
                return false
            }
            throw corrupt("Expected boolean")
        }

        private mutating func readInt() throws -> Int {
            skipWS()
            guard pos < count else { throw corrupt("Expected integer") }
            let numStart = pos
            var negative = false
            if base[pos] == 0x2D {
                negative = true
                pos += 1
                guard pos < count else { throw corrupt("Expected digit after '-'") }
            }
            let first = base[pos]
            guard first >= 0x30 && first <= 0x39 else {
                throw corrupt("Expected digit")
            }
            if first == 0x30 {
                pos += 1
                if pos < count {
                    let next = base[pos]
                    if next >= 0x30 && next <= 0x39 {
                        throw corrupt("Leading zero in JSON number")
                    }
                    if next == 0x2E || next == 0x65 || next == 0x45 {
                        return try readFloatAsInt(start: numStart)
                    }
                }
                return 0
            }

            var magnitude = UInt64(first &- 0x30)
            pos += 1
            var overflow = false
            while pos < count {
                let b = base[pos]
                guard b >= 0x30 && b <= 0x39 else { break }
                let (m, ov1) = magnitude.multipliedReportingOverflow(by: 10)
                let (s, ov2) = m.addingReportingOverflow(UInt64(b &- 0x30))
                if ov1 || ov2 { overflow = true }
                magnitude = s
                pos += 1
            }
            if pos < count {
                let next = base[pos]
                if next == 0x2E || next == 0x65 || next == 0x45 {
                    return try readFloatAsInt(start: numStart)
                }
            }
            guard !overflow else { throw corrupt("Integer overflow") }
            if negative {
                let minMag = UInt64(Int.max) &+ 1
                guard magnitude <= minMag else { throw corrupt("Integer overflow") }
                return magnitude == minMag ? Int.min : -Int(magnitude)
            } else {
                guard magnitude <= UInt64(Int.max) else { throw corrupt("Integer overflow") }
                return Int(magnitude)
            }
        }

        private mutating func scanNumberFractionAndExponent() throws {
            if pos < count && base[pos] == 0x2E { // '.'
                pos += 1
                guard pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 else {
                    throw corrupt("Expected digit after '.'")
                }
                while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 {
                    pos += 1
                }
            }
            if pos < count && (base[pos] == 0x65 || base[pos] == 0x45) { // 'e' / 'E'
                pos += 1
                if pos < count && (base[pos] == 0x2B || base[pos] == 0x2D) {
                    pos += 1
                }
                guard pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 else {
                    throw corrupt("Expected digit in exponent")
                }
                while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 {
                    pos += 1
                }
            }
        }

        private mutating func readFloatAsInt(start: Int) throws -> Int {
            try scanNumberFractionAndExponent()
            let str = String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: pos - start), as: UTF8.self)
            guard let doubleValue = Double(str), let exact = Int(exactly: doubleValue) else {
                throw corrupt("Number is not an exact Int")
            }
            return exact
        }

        /// Mirrors `(try? container.decodeIfPresent(UInt64.self, ...)) ?? nil`.
        private mutating func readOptionalUInt64Lossy() throws -> UInt64? {
            skipWS()
            guard pos < count else { throw corrupt("Expected value") }
            let numStart = pos
            let first = base[pos]
            guard first >= 0x30 && first <= 0x39 else {
                try skipValue()
                return nil
            }
            if first == 0x30 {
                pos += 1
                if pos < count {
                    let next = base[pos]
                    if next >= 0x30 && next <= 0x39 {
                        throw corrupt("Leading zero in JSON number")
                    }
                    if next == 0x2E || next == 0x65 || next == 0x45 {
                        try scanNumberFractionAndExponent()
                        let str = String(
                            decoding: UnsafeBufferPointer(start: base.advanced(by: numStart), count: pos - numStart),
                            as: UTF8.self)
                        return Double(str).flatMap(UInt64.init(exactly:))
                    }
                }
                return 0
            }
            var value = UInt64(first &- 0x30)
            pos += 1
            var overflow = false
            while pos < count {
                let b = base[pos]
                guard b >= 0x30 && b <= 0x39 else { break }
                let (m, ov1) = value.multipliedReportingOverflow(by: 10)
                let (s, ov2) = m.addingReportingOverflow(UInt64(b &- 0x30))
                if ov1 || ov2 { overflow = true }
                value = s
                pos += 1
            }
            if pos < count && (base[pos] == 0x2E || base[pos] == 0x65 || base[pos] == 0x45) {
                try scanNumberFractionAndExponent()
                let str = String(
                    decoding: UnsafeBufferPointer(start: base.advanced(by: numStart), count: pos - numStart),
                    as: UTF8.self)
                return Double(str).flatMap(UInt64.init(exactly:))
            }
            return overflow ? nil : value
        }

        private mutating func readKeySlice() throws -> KeySlice {
            skipWS()
            guard pos < count, base[pos] == 0x22 else {
                throw corrupt("Expected JSON string")
            }
            let quotePos = pos
            pos += 1
            let start = pos
            var hasNonASCII = false
            while pos < count {
                let b = base[pos]
                if b == 0x22 { // '"'
                    let len = pos - start
                    pos += 1
                    if hasNonASCII {
                        guard String(
                            validating: UnsafeBufferPointer(start: base.advanced(by: start), count: len),
                            as: UTF8.self) != nil
                        else { throw corrupt("Invalid UTF-8 in JSON string") }
                    }
                    return .unescaped(start: start, length: len)
                }
                if b == 0x5C { // '\'
                    pos = quotePos
                    return .escaped(try readString())
                }
                if b < 0x20 {
                    throw corrupt("Unescaped control character in JSON string")
                }
                if b >= 0x80 {
                    hasNonASCII = true
                }
                pos += 1
            }
            throw corrupt("Unterminated JSON string")
        }

        private mutating func readString() throws -> String {
            skipWS()
            guard pos < count, base[pos] == 0x22 else {
                throw corrupt("Expected JSON string")
            }
            pos += 1
            let start = pos
            var hasNonASCII = false
            while pos < count {
                let b = base[pos]
                if b == 0x22 { // '"'
                    let len = pos - start
                    pos += 1
                    if len == 0 { return "" }
                    let buf = UnsafeBufferPointer(start: base.advanced(by: start), count: len)
                    if !hasNonASCII {
                        return String(decoding: buf, as: UTF8.self)
                    }
                    guard let decoded = String(validating: buf, as: UTF8.self) else {
                        throw corrupt("Invalid UTF-8 in JSON string")
                    }
                    return decoded
                }
                if b == 0x5C { // '\'
                    return try readEscapedString(prefixStart: start)
                }
                if b < 0x20 {
                    throw corrupt("Unescaped control character in JSON string")
                }
                if b >= 0x80 {
                    hasNonASCII = true
                }
                pos += 1
            }
            throw corrupt("Unterminated JSON string")
        }

        private mutating func readHex4() throws -> UInt16 {
            guard pos + 4 <= count,
                  let n0 = Self.hexNibble(base[pos]),
                  let n1 = Self.hexNibble(base[pos + 1]),
                  let n2 = Self.hexNibble(base[pos + 2]),
                  let n3 = Self.hexNibble(base[pos + 3])
            else { throw corrupt("Invalid \\uXXXX escape") }
            pos += 4
            return (UInt16(n0) << 12) | (UInt16(n1) << 8) | (UInt16(n2) << 4) | UInt16(n3)
        }

        private mutating func readEscapedString(prefixStart: Int) throws -> String {
            var out: [UInt8] = []
            let prefixLen = pos - prefixStart
            out.reserveCapacity(prefixLen + 16)
            if prefixLen > 0 {
                out.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: prefixStart), count: prefixLen))
            }
            while pos < count {
                let b = base[pos]
                if b == 0x22 { // '"'
                    pos += 1
                    guard let decoded = String(validating: out, as: UTF8.self) else {
                        throw corrupt("Invalid UTF-8 in escaped JSON string")
                    }
                    return decoded
                }
                if b == 0x5C { // '\'
                    pos += 1
                    guard pos < count else { throw corrupt("Unterminated escape in JSON string") }
                    let esc = base[pos]
                    pos += 1
                    switch esc {
                    case 0x22: out.append(0x22) // \"
                    case 0x5C: out.append(0x5C) // \\
                    case 0x2F: out.append(0x2F) // \/
                    case 0x62: out.append(0x08) // \b
                    case 0x66: out.append(0x0C) // \f
                    case 0x6E: out.append(0x0A) // \n
                    case 0x72: out.append(0x0D) // \r
                    case 0x74: out.append(0x09) // \t
                    case 0x75: // \uXXXX
                        let unit = try readHex4()
                        if unit >= 0xD800 && unit <= 0xDBFF {
                            guard pos + 2 <= count, base[pos] == 0x5C, base[pos + 1] == 0x75 else {
                                throw corrupt("Lone high surrogate in JSON string")
                            }
                            pos += 2
                            let low = try readHex4()
                            guard low >= 0xDC00 && low <= 0xDFFF else {
                                throw corrupt("Invalid low surrogate in JSON string")
                            }
                            let combined = 0x10000 &+ ((UInt32(unit) &- 0xD800) << 10) &+ (UInt32(low) &- 0xDC00)
                            guard let scalar = Unicode.Scalar(combined) else {
                                throw corrupt("Invalid Unicode scalar")
                            }
                            for utf8Byte in scalar.utf8 { out.append(utf8Byte) }
                        } else if unit >= 0xDC00 && unit <= 0xDFFF {
                            throw corrupt("Lone low surrogate in JSON string")
                        } else {
                            guard let scalar = Unicode.Scalar(unit) else {
                                throw corrupt("Invalid Unicode scalar")
                            }
                            for utf8Byte in scalar.utf8 { out.append(utf8Byte) }
                        }
                    default:
                        throw corrupt("Unknown escape character in JSON string")
                    }
                    continue
                }
                if b < 0x20 {
                    throw corrupt("Unescaped control character in JSON string")
                }
                // Copy maximal unescaped chunk in one slice.
                let chunkStart = pos
                pos += 1
                while pos < count {
                    let c = base[pos]
                    if c == 0x22 || c == 0x5C || c < 0x20 { break }
                    pos += 1
                }
                out.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: chunkStart), count: pos - chunkStart))
            }
            throw corrupt("Unterminated escaped JSON string")
        }

        private mutating func skipValue() throws {
            skipWS()
            guard pos < count else { throw corrupt("Unexpected end of JSON value") }
            switch base[pos] {
            case 0x7B: // '{'
                depth += 1
                guard depth <= Self.maxDepth else { throw corrupt("JSON nesting depth exceeded") }
                defer { depth -= 1 }
                pos += 1
                skipWS()
                guard pos < count else { throw corrupt("Unterminated skipped object") }
                if base[pos] == 0x7D {
                    pos += 1
                    return
                }
                while true {
                    try skipString()
                    try expectColon()
                    try skipValue()
                    skipWS()
                    guard pos < count else { throw corrupt("Unterminated skipped object") }
                    let sep = base[pos]
                    if sep == 0x2C {
                        pos += 1
                    } else if sep == 0x7D {
                        pos += 1
                        return
                    } else {
                        throw corrupt("Expected ',' or '}' in skipped object")
                    }
                }
            case 0x5B: // '['
                depth += 1
                guard depth <= Self.maxDepth else { throw corrupt("JSON nesting depth exceeded") }
                defer { depth -= 1 }
                pos += 1
                skipWS()
                guard pos < count else { throw corrupt("Unterminated skipped array") }
                if base[pos] == 0x5D {
                    pos += 1
                    return
                }
                while true {
                    try skipValue()
                    skipWS()
                    guard pos < count else { throw corrupt("Unterminated skipped array") }
                    let sep = base[pos]
                    if sep == 0x2C {
                        pos += 1
                    } else if sep == 0x5D {
                        pos += 1
                        return
                    } else {
                        throw corrupt("Expected ',' or ']' in skipped array")
                    }
                }
            case 0x22: // '"'
                try skipString()
            case 0x74: // 't'
                guard pos + 4 <= count,
                      base[pos + 1] == 0x72, base[pos + 2] == 0x75, base[pos + 3] == 0x65
                else { throw corrupt("Invalid true literal") }
                pos += 4
            case 0x66: // 'f'
                guard pos + 5 <= count,
                      base[pos + 1] == 0x61, base[pos + 2] == 0x6C, base[pos + 3] == 0x73, base[pos + 4] == 0x65
                else { throw corrupt("Invalid false literal") }
                pos += 5
            case 0x6E: // 'n'
                guard pos + 4 <= count,
                      base[pos + 1] == 0x75, base[pos + 2] == 0x6C, base[pos + 3] == 0x6C
                else { throw corrupt("Invalid null literal") }
                pos += 4
            case 0x2D, 0x30...0x39:
                try skipNumber()
            default:
                throw corrupt("Unexpected token in JSON value")
            }
        }

        private mutating func skipString() throws {
            skipWS()
            guard pos < count, base[pos] == 0x22 else {
                throw corrupt("Expected JSON string")
            }
            pos += 1
            while pos < count {
                let b = base[pos]
                if b == 0x22 {
                    pos += 1
                    return
                }
                if b == 0x5C {
                    pos += 1
                    guard pos < count else { throw corrupt("Unterminated escape in skipped string") }
                    let esc = base[pos]
                    pos += 1
                    switch esc {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        break
                    case 0x75:
                        _ = try readHex4()
                    default:
                        throw corrupt("Unknown escape in skipped string")
                    }
                    continue
                }
                if b < 0x20 {
                    throw corrupt("Unescaped control character in skipped string")
                }
                pos += 1
            }
            throw corrupt("Unterminated skipped string")
        }

        private mutating func skipNumber() throws {
            if pos < count && base[pos] == 0x2D {
                pos += 1
            }
            guard pos < count else { throw corrupt("Expected digit in skipped number") }
            let first = base[pos]
            guard first >= 0x30 && first <= 0x39 else {
                throw corrupt("Expected digit in skipped number")
            }
            if first == 0x30 {
                pos += 1
                if pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 {
                    throw corrupt("Leading zero in skipped number")
                }
            } else {
                pos += 1
                while pos < count && base[pos] >= 0x30 && base[pos] <= 0x39 {
                    pos += 1
                }
            }
            try scanNumberFractionAndExponent()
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

        init(foreground: RGB?, background: RGB?, cursor: RGB?) {
            self.foreground = foreground
            self.background = background
            self.cursor = cursor
        }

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
