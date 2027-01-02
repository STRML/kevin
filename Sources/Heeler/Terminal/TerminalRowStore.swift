import CoreGraphics
import Foundation

/// UserDefaults gate for native `UIScrollView` smooth pixel scrolling on cmux panes.
/// On by default; turning it off steps scrolls in discrete whole rows.
enum TerminalNativeScroll {
    nonisolated static let defaultsKey = "terminal.pixel-scrolling"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }
}

/// One styled run of text on a terminal row.
struct TerminalStyledRun: Equatable, Sendable {
    var column: Int
    var width: Int
    var text: String
    var style: CmuxGrid.Style
}

/// One rendered row in `TerminalRowStore`, storing both styled runs (for CoreText tile drawing)
/// and cached plain text (for fast shift matching and equality checks).
struct TerminalStyledRow: Equatable, Sendable {
    static let empty = TerminalStyledRow(runs: [], plainText: "")

    var runs: [TerminalStyledRun]
    var plainText: String

    init(runs: [TerminalStyledRun], plainText: String? = nil) {
        self.runs = runs
        self.plainText = plainText ?? Self.composePlainText(from: runs)
    }

    private static func composePlainText(from runs: [TerminalStyledRun]) -> String {
        guard !runs.isEmpty else { return "" }
        if runs.count == 1, runs[0].column == 0 {
            return runs[0].text
        }
        var output = ""
        var edge = 0
        for run in runs {
            if run.column > edge {
                output += String(repeating: " ", count: run.column - edge)
            }
            output += run.text
            edge = max(edge, run.column + run.width)
        }
        return output
    }

    /// Extracts the plain text overlapping `columnRange`, respecting cell widths
    /// of wide CJK/emoji characters and inserting spaces for gaps between runs.
    func cellText(in columnRange: Range<Int>) -> String {
        guard !columnRange.isEmpty else { return "" }
        let lower = max(0, columnRange.lowerBound)
        let upper = columnRange.upperBound
        guard lower < upper, !runs.isEmpty else { return "" }

        var output = ""
        var edge = lower
        for run in runs {
            let runEnd = run.column + run.width
            if runEnd <= lower { continue }
            if run.column >= upper { break }
            if run.column > edge {
                output += String(repeating: " ", count: run.column - edge)
                edge = run.column
            }
            var col = run.column
            for ch in run.text {
                let w = max(1, CmuxCellWidth.of(ch))
                let chEnd = col + w
                if chEnd > lower && col < upper {
                    output.append(ch)
                    edge = max(edge, chEnd)
                }
                col = chEnd
                if col >= upper { break }
            }
        }
        return output
    }

    /// Returns the contiguous cell-column range for the word token at `column`,
    /// falling back to a punctuation run or a single cell on whitespace.
    func wordColumnRange(at column: Int) -> Range<Int> {
        let targetCol = max(0, column)
        guard !runs.isEmpty else { return targetCol..<(targetCol + 1) }

        enum TokenClass: Equatable {
            case word
            case punctuation
            case space
        }

        func classify(_ ch: Character) -> TokenClass {
            if ch.isWhitespace { return .space }
            if ch.isLetter || ch.isNumber || ch == "_" { return .word }
            return .punctuation
        }

        var cells: [(start: Int, end: Int, kind: TokenClass)] = []
        var cursor = 0
        for run in runs {
            if run.column > cursor {
                for gap in cursor..<run.column {
                    cells.append((gap, gap + 1, .space))
                }
                cursor = run.column
            }
            var col = run.column
            for ch in run.text {
                let w = max(1, CmuxCellWidth.of(ch))
                cells.append((col, col + w, classify(ch)))
                col += w
            }
            cursor = max(cursor, col)
        }

        guard let hitIndex = cells.firstIndex(where: { $0.start <= targetCol && targetCol < $0.end }) else {
            return targetCol..<(targetCol + 1)
        }
        let kind = cells[hitIndex].kind
        guard kind != .space else {
            return cells[hitIndex].start..<cells[hitIndex].end
        }
        var first = hitIndex
        while first > 0, cells[first - 1].kind == kind {
            first -= 1
        }
        var last = hitIndex
        while last + 1 < cells.count, cells[last + 1].kind == kind {
            last += 1
        }
        return cells[first].start..<cells[last].end
    }
}

/// Which band of `TerminalHistoryScrollView` a cell coordinate or match belongs to.
enum TerminalHistoryRegion: Equatable, Sendable {
    case pinnedTop
    case body
    case pinnedBottom
}

/// 0-based cell position within one region of `TerminalRowStore`.
struct TerminalHistoryCell: Equatable, Comparable, Sendable {
    var row: Int
    var column: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.row != rhs.row ? lhs.row < rhs.row : lhs.column < rhs.column
    }
}

/// Ordered selection span within one region of `TerminalRowStore`.
struct TerminalHistorySelectionRange: Equatable, Sendable {
    var region: TerminalHistoryRegion
    var anchor: TerminalHistoryCell
    var head: TerminalHistoryCell

    var start: TerminalHistoryCell { min(anchor, head) }
    var end: TerminalHistoryCell { max(anchor, head) }
}

/// One case-insensitive search match inside `TerminalRowStore`.
struct TerminalSearchMatch: Equatable, Sendable {
    var region: TerminalHistoryRegion
    var row: Int
    var columnRange: Range<Int>
}

/// Rows at the top and bottom of an alternate-screen TUI that remain fixed across a scroll
/// (e.g. a header bar or an agent CLI's input box and status line).
struct TerminalPinnedBands: Equatable, Sendable {
    var top = 0
    var bottom = 0

    var isEmpty: Bool { top == 0 && bottom == 0 }

    static func between(old: [String], new: [String]) -> TerminalPinnedBands {
        let count = min(old.count, new.count)
        var top = 0
        while top < count, old[top] == new[top] { top += 1 }
        if top == 0, count >= 4, old[1] == new[1], old[2] == new[2] {
            var probe = 1
            while probe < count, old[probe] == new[probe] { probe += 1 }
            top = probe
        }
        while top > 0, isBlank(old[top - 1]) { top -= 1 }
        var bottom = 0
        if old.count == new.count {
            while bottom < count - top, old[count - 1 - bottom] == new[count - 1 - bottom] { bottom += 1 }
            if bottom == 0, count - top >= 4,
               old[count - 2] == new[count - 2], old[count - 3] == new[count - 3]
            {
                // Allow a single ticking status bar on the bottom row (e.g. clock / usage %)
                // when at least two static chrome rows immediately above it stay identical.
                var probe = 1
                while probe < count - top, old[count - 1 - probe] == new[count - 1 - probe] { probe += 1 }
                bottom = probe
            }
            while bottom > 0, isBlank(old[count - bottom]) { bottom -= 1 }
        }
        guard top + bottom <= count - 2 else { return TerminalPinnedBands() }
        return TerminalPinnedBands(top: top, bottom: bottom)
    }

    private static func isBlank(_ row: String) -> Bool {
        row.allSatisfy(\.isWhitespace)
    }
}

/// Structural diff returned by ``TerminalRowStore/ingest(_:localColumns:localRows:preserveHistoryOnUnmatched:)``.
struct TerminalRowStoreUpdate: Equatable, Sendable {
    /// Rows newly prepended at index 0 of `bodyRows` (e.g. alt-screen upward prefetch).
    /// Callers add `prependedTopRows * rowHeight` to `UIScrollView.contentOffset.y` so visible
    /// rows stay locked in place under the finger.
    var prependedTopRows = 0
    /// Extra row offset adjustment when `pinnedTopRows` grows or shrinks dynamically mid-scroll.
    var pinnedTopOffsetAdjustment = 0
    /// Oldest rows evicted from index 0 to stay within `maxRows`.
    var trimmedTopRows = 0
    /// New rows appended at the bottom of `bodyRows`.
    var appendedBottomRows = 0
    /// Contiguous range of row indices in `bodyRows` whose content changed.
    var dirtyRowRange: Range<Int>?
    /// Whether `pinnedTopRows` or `pinnedBottomRows` changed visually or in height.
    var pinnedBandsChanged = false
    /// Whether the entire canvas was reset (screen switch, resize, or revision discontinuity).
    var reset = false
    /// Whether an alternate-screen frame could not be matched to the previous frame
    /// (for example when a remote scroll burst overshot the viewport with no row overlap).
    var unmatched = false
}

/// Local styled-row canvas backing ``TerminalHistoryScrollView`` for both primary-screen
/// real scrollback (loaded from cmux `max_scrollback_rows` + incremented by `history_rows`)
/// and alternate-screen TUIs (stitched from streaming frames and upward wheel prefetch).
struct TerminalRowStore: Sendable {
    static let defaultMaxRows = 5_000

    enum Mode: Equatable, Sendable {
        case primary
        case alternate
    }

    let maxRows: Int
    private(set) var mode: Mode = .primary
    private(set) var surfaceID = ""
    private(set) var renderEpoch = ""
    private(set) var columns = 0
    private(set) var viewportRows = 0
    private var sourceColumns = 0
    private(set) var theme: CmuxGrid.Theme?

    /// Ordered scrollable body rows (oldest at index 0, newest at `count - 1`).
    private(set) var bodyRows: [TerminalStyledRow] = []
    private(set) var pinnedTopRows: [TerminalStyledRow] = []
    private(set) var pinnedBottomRows: [TerminalStyledRow] = []

    /// Where the live viewport's body starts inside `bodyRows`.
    /// In `.primary` mode, always `max(0, bodyRows.count - viewportRows)`.
    /// In `.alternate` mode, moves up/down as the remote TUI scrolls inside the stitched canvas.
    private(set) var liveWindowStart = 0
    /// Remaining lines below the remote viewport reported by an alternate-screen
    /// TUI's own downward scroll indicator (e.g. `↓ 51 lines` -> `51`,
    /// `↓ Scroll to bottom` -> `1`), or `nil` when none is shown.
    private(set) var remoteScrollBackLines: Int?

    // Primary-screen incremental merge state.
    private(set) var rowSpaceRevision: UInt64?
    private(set) var historyTotal: UInt64?

    // Alternate-screen frame stitching state.
    private var lastLiveRows: [TerminalStyledRow] = []
    private var lastLivePlainKeys: [String] = []
    private var lastLivePlainKeysColumns = 0
    private var activeBands = TerminalPinnedBands()
    /// Blank rows above a server grid shorter than the local viewport. They are
    /// filler, never transcript.
    private var liveTopPadding = 0
    /// The padding `lastLiveRows` was laid out with.
    private var lastLiveTopPadding = 0

    init(maxRows: Int = defaultMaxRows) {
        self.maxRows = max(64, maxRows)
    }

    var isEmpty: Bool { bodyRows.isEmpty }

    var visibleBodyRowCount: Int {
        max(1, viewportRows - pinnedTopRows.count - pinnedBottomRows.count)
    }

    /// Estimated scrollable body height even before the first scroll discovers `activeBands`,
    /// subtracting any visible sticky top header or bottom input dock on alternate-screen TUIs.
    var estimatedScrollableBodyRowCount: Int {
        guard mode == .alternate, activeBands.isEmpty, !lastLiveRows.isEmpty else {
            return visibleBodyRowCount
        }
        let keys = cachedLastLivePlainKeys(forColumns: columns)
        let top = Self.stickyTopHeaderRowCount(in: keys)
        let bottom = Self.bottomInputDock(in: keys)?.rowCount ?? 0
        let remaining = viewportRows - top - bottom
        return remaining >= 2 ? remaining : visibleBodyRowCount
    }

    /// 0-based local viewport row aimed at the middle of the scrollable transcript body
    /// (below any pinned top header and above any pinned bottom footer / agy todo-list dock),
    /// so remote SGR wheel reports never land on an expanded footer widget.
    var preferredRemoteScrollRow: Int? {
        guard viewportRows > 0 else { return nil }
        let top: Int
        let bottom: Int
        if !activeBands.isEmpty {
            top = activeBands.top
            bottom = activeBands.bottom
        } else if mode == .alternate, !lastLiveRows.isEmpty {
            let keys = cachedLastLivePlainKeys(forColumns: columns)
            top = Self.stickyTopHeaderRowCount(in: keys)
            bottom = Self.bottomInputDock(in: keys)?.rowCount ?? 0
        } else {
            top = 0
            bottom = 0
        }
        let clampedTop = min(max(0, top), max(0, viewportRows - 1))
        let clampedBottom = min(max(0, bottom), max(0, viewportRows - clampedTop - 1))
        let bodyEnd = max(clampedTop + 1, viewportRows - clampedBottom)
        return min(viewportRows - 1, clampedTop + (bodyEnd - clampedTop) / 2)
    }

    /// How many rows below the remote TUI's current viewport exist in `bodyRows`.
    /// Zero when the remote TUI is at the newest edge of the canvas.
    var distanceFromLiveBottom: Int {
        guard mode == .alternate else { return 0 }
        let bottomStart = max(0, bodyRows.count - visibleBodyRowCount)
        return max(0, bottomStart - liveWindowStart)
    }

    func rows(in region: TerminalHistoryRegion) -> [TerminalStyledRow] {
        switch region {
        case .pinnedTop: pinnedTopRows
        case .body: bodyRows
        case .pinnedBottom: pinnedBottomRows
        }
    }

    /// Extracts plain text across `range`, trimming trailing spaces per line
    /// and joining multi-row selections with `\n`.
    func selectedText(in range: TerminalHistorySelectionRange) -> String {
        let regionRows = rows(in: range.region)
        guard !regionRows.isEmpty else { return "" }
        let start = range.start
        let end = range.end
        guard start.row >= 0, start.row < regionRows.count else { return "" }
        let clampedEndRow = min(regionRows.count - 1, max(start.row, end.row))
        let maxCol = max(1, columns)

        func trimTrailingSpaces(_ text: String) -> String {
            var idx = text.endIndex
            while idx > text.startIndex {
                let prev = text.index(before: idx)
                if text[prev] == " " {
                    idx = prev
                } else {
                    break
                }
            }
            return String(text[..<idx])
        }

        if start.row == clampedEndRow {
            let low = max(0, min(maxCol, start.column))
            let high = max(low, min(maxCol, end.column + 1))
            return trimTrailingSpaces(regionRows[start.row].cellText(in: low..<high))
        }

        var lines: [String] = []
        lines.reserveCapacity(clampedEndRow - start.row + 1)
        for rowIdx in start.row...clampedEndRow {
            let low = rowIdx == start.row ? max(0, min(maxCol, start.column)) : 0
            let high = rowIdx == clampedEndRow ? max(0, min(maxCol, end.column + 1)) : maxCol
            lines.append(trimTrailingSpaces(regionRows[rowIdx].cellText(in: low..<high)))
        }
        return lines.joined(separator: "\n")
    }

    /// Case-insensitive search across pinned top, body, and pinned bottom rows
    /// in document order, returning exact 0-based cell column ranges.
    func search(query: String) -> [TerminalSearchMatch] {
        guard !query.isEmpty else { return [] }
        let queryBytes = Array(query.utf8)
        let isASCIIQuery = queryBytes.allSatisfy { $0 < 0x80 }
        let lowerQueryBytes: [UInt8] = isASCIIQuery ? queryBytes.map { Self.asciiLower($0) } : []
        var matches: [TerminalSearchMatch] = []

        func scan(_ rows: [TerminalStyledRow], region: TerminalHistoryRegion) {
            for (rowIdx, row) in rows.enumerated() {
                let text = row.plainText
                guard !text.isEmpty else { continue }
                if isASCIIQuery, text.utf8.count >= lowerQueryBytes.count,
                   text.utf8.allSatisfy({ $0 < 0x80 })
                {
                    let foundOffsets: [Int]? = text.utf8.withContiguousStorageIfAvailable { buf in
                        guard let base = buf.baseAddress else { return [] }
                        let count = buf.count
                        let qCount = lowerQueryBytes.count
                        var hits: [Int] = []
                        var i = 0
                        while i <= count - qCount {
                            var matched = true
                            for j in 0..<qCount {
                                if Self.asciiLower(base[i + j]) != lowerQueryBytes[j] {
                                    matched = false
                                    break
                                }
                            }
                            if matched {
                                hits.append(i)
                                i += qCount
                            } else {
                                i += 1
                            }
                        }
                        return hits
                    }
                    if let foundOffsets {
                        let qCount = lowerQueryBytes.count
                        for start in foundOffsets {
                            matches.append(TerminalSearchMatch(
                                region: region, row: rowIdx, columnRange: start..<(start + qCount)))
                        }
                    } else {
                        Self.scanASCIISlow(
                            text: text, lowerQueryBytes: lowerQueryBytes,
                            region: region, row: rowIdx, into: &matches)
                    }
                    continue
                }
                Self.scanUnicode(
                    text: text, query: query, region: region, row: rowIdx, into: &matches)
            }
        }

        scan(pinnedTopRows, region: .pinnedTop)
        scan(bodyRows, region: .body)
        scan(pinnedBottomRows, region: .pinnedBottom)
        return matches
    }

    @inline(__always)
    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 0x20) : byte
    }

    private static func scanASCIISlow(
        text: String,
        lowerQueryBytes: [UInt8],
        region: TerminalHistoryRegion,
        row: Int,
        into matches: inout [TerminalSearchMatch]
    ) {
        let bytes = Array(text.utf8)
        let qCount = lowerQueryBytes.count
        guard bytes.count >= qCount else { return }
        var i = 0
        while i <= bytes.count - qCount {
            var matched = true
            for j in 0..<qCount {
                if asciiLower(bytes[i + j]) != lowerQueryBytes[j] {
                    matched = false
                    break
                }
            }
            if matched {
                matches.append(TerminalSearchMatch(region: region, row: row, columnRange: i..<(i + qCount)))
                i += qCount
            } else {
                i += 1
            }
        }
    }

    private static func scanUnicode(
        text: String,
        query: String,
        region: TerminalHistoryRegion,
        row: Int,
        into matches: inout [TerminalSearchMatch]
    ) {
        var searchStart = text.startIndex
        var cursorIndex = text.startIndex
        var cursorCol = 0
        while searchStart < text.endIndex,
              let found = text.range(of: query, options: .caseInsensitive, range: searchStart..<text.endIndex)
        {
            while cursorIndex < found.lowerBound {
                cursorCol += max(1, CmuxCellWidth.of(text[cursorIndex]))
                cursorIndex = text.index(after: cursorIndex)
            }
            let startCol = cursorCol
            var endCol = startCol
            var spanIdx = found.lowerBound
            while spanIdx < found.upperBound {
                endCol += max(1, CmuxCellWidth.of(text[spanIdx]))
                spanIdx = text.index(after: spanIdx)
            }
            cursorIndex = found.upperBound
            cursorCol = endCol
            if endCol > startCol {
                matches.append(TerminalSearchMatch(
                    region: region, row: row, columnRange: startCol..<endCol))
            }
            searchStart = found.upperBound > found.lowerBound
                ? found.upperBound
                : text.index(after: found.lowerBound)
        }
    }

    /// Trims any stale rows below the live viewport and refreshes the live window
    /// from `lastLiveRows`, used when downward remote-scroll sync confirms the
    /// remote TUI is already resting at its real live bottom.
    @discardableResult
    mutating func snapToLiveBottom() -> TerminalRowStoreUpdate {
        guard mode == .alternate, !lastLiveRows.isEmpty else { return TerminalRowStoreUpdate() }
        let liveBody = Self.sliceBody(lastLiveRows, bands: activeBands)
        let targetEnd = liveWindowStart + liveBody.count
        var update = TerminalRowStoreUpdate()
        if bodyRows.count > targetEnd {
            bodyRows.removeSubrange(targetEnd..<bodyRows.count)
        } else if bodyRows.count < targetEnd {
            bodyRows.append(contentsOf: Array(repeating: .empty, count: targetEnd - bodyRows.count))
        }
        var firstDirty: Int?
        var lastDirty: Int?
        for (offset, incoming) in liveBody.enumerated() {
            let idx = liveWindowStart + offset
            let incomingKey = Self.rowMatchKey(incoming, columns: columns)
            if Self.isTransientScrollIndicator(incomingKey) { continue }
            if bodyRows[idx] != incoming {
                bodyRows[idx] = incoming
                firstDirty = firstDirty ?? idx
                lastDirty = idx + 1
            }
        }
        if let firstDirty, let lastDirty {
            update.dirtyRowRange = firstDirty..<lastDirty
        }
        remoteScrollBackLines = nil
        return update
    }

    mutating func reset() {
        surfaceID = ""
        renderEpoch = ""
        columns = 0
        viewportRows = 0
        theme = nil
        bodyRows = []
        pinnedTopRows = []
        pinnedBottomRows = []
        liveWindowStart = 0
        remoteScrollBackLines = nil
        rowSpaceRevision = nil
        historyTotal = nil
        lastLiveRows = []
        lastLivePlainKeys = []
        lastLivePlainKeysColumns = 0
        activeBands = TerminalPinnedBands()
        liveTopPadding = 0
        lastLiveTopPadding = 0
    }

    /// Ingests one `CmuxGrid` frame into the local row canvas.
    /// Pass `preserveHistoryOnUnmatched: true` while the user is actively scrolled into history
    /// so a transient unmatched alt-screen redraw does not discard their local canvas.
    @discardableResult
    mutating func ingest(
        _ grid: CmuxGrid,
        localColumns: Int? = nil,
        localRows: Int? = nil,
        preserveHistoryOnUnmatched: Bool = false
    ) -> TerminalRowStoreUpdate {
        guard grid.isFull, grid.isPaintable else { return TerminalRowStoreUpdate() }

        let targetCols = max(1, localColumns ?? grid.columns)
        let targetRows = max(1, localRows ?? grid.rows)
        let targetMode: Mode = grid.activeScreen == .alternate ? .alternate : .primary
        let top = CmuxGrid.firstRow(
            gridRows: grid.rows, localRows: targetRows, cursorRow: grid.cursor?.row)

        let rawLive = Self.buildRows(
            from: grid.rowSpans,
            count: grid.rows,
            columns: grid.columns,
            spansSortedByColumn: grid.scrollbackProvenance.rowSpansSorted)
        let padCount = max(0, targetRows - grid.rows)
        let renderedRows: [TerminalStyledRow] = (top..<min(grid.rows, top + targetRows)).map {
            Self.clip(rawLive[$0], to: targetCols)
        }
        let clippedLive: [TerminalStyledRow]
        if targetMode == .alternate, padCount > 0 {
            clippedLive = Array(repeating: .empty, count: padCount) + renderedRows
        } else {
            clippedLive = renderedRows + Array(repeating: .empty, count: padCount)
        }

        let geometryChanged = surfaceID != grid.surfaceID
            || renderEpoch != grid.renderEpoch
            || columns != targetCols
            || viewportRows != targetRows
            || mode != targetMode

        theme = grid.theme ?? theme

        if targetMode == .primary {
            return ingestPrimary(
                grid: grid,
                cols: targetCols,
                rows: targetRows,
                live: clippedLive,
                geometryChanged: geometryChanged)
        } else {
            return ingestAlternate(
                grid: grid,
                cols: targetCols,
                rows: targetRows,
                live: clippedLive,
                topPadding: padCount,
                geometryChanged: geometryChanged,
                preserveHistoryOnUnmatched: preserveHistoryOnUnmatched)
        }
    }

    // MARK: - Primary Screen (Real Scrollback)

    private mutating func ingestPrimary(
        grid: CmuxGrid,
        cols: Int,
        rows: Int,
        live: [TerminalStyledRow],
        geometryChanged: Bool
    ) -> TerminalRowStoreUpdate {
        if !geometryChanged,
           !bodyRows.isEmpty,
           let storedRev = rowSpaceRevision,
           storedRev == grid.rowSpaceRevision,
           let prevTotal = historyTotal,
           let nextTotal = grid.historyRows,
           nextTotal >= prevTotal
        {
            let delta = Int(clamping: nextTotal - prevTotal)
            let storedHistoryCount = max(0, bodyRows.count - viewportRows)
            let targetHistoryCount = min(max(0, maxRows - live.count), grid.hydratedScrollbackRows)
            if delta <= grid.scrollbackRows, storedHistoryCount + delta >= targetHistoryCount {
                var update = TerminalRowStoreUpdate()

                if delta == 0 {
                    if bodyRows.count == storedHistoryCount + live.count {
                        var firstDirty: Int?
                        var lastDirty: Int?
                        for offset in 0..<live.count {
                            let idx = storedHistoryCount + offset
                            let incoming = live[offset]
                            if bodyRows[idx] != incoming {
                                bodyRows[idx] = incoming
                                firstDirty = firstDirty ?? idx
                                lastDirty = idx + 1
                            }
                        }
                        if let firstDirty, let lastDirty {
                            update.dirtyRowRange = firstDirty..<lastDirty
                        }
                    } else {
                        bodyRows.replaceSubrange(storedHistoryCount..<bodyRows.count, with: live)
                        update.dirtyRowRange = storedHistoryCount..<bodyRows.count
                    }
                } else {
                    let tailRange = (grid.scrollbackRows - delta)..<grid.scrollbackRows
                    let newlyPushed = Self.buildRows(
                        from: grid.scrollbackSpans, rowRange: tailRange, columns: grid.columns
                    ).map { Self.clip($0, to: cols) }

                    bodyRows.removeLast(bodyRows.count - storedHistoryCount)
                    bodyRows.append(contentsOf: newlyPushed)
                    update.appendedBottomRows = delta
                    let liveStartBeforeTrim = bodyRows.count
                    bodyRows.append(contentsOf: live)

                    if bodyRows.count > maxRows {
                        let excess = bodyRows.count - maxRows
                        bodyRows.removeFirst(excess)
                        update.trimmedTopRows = excess
                    }

                    let dirtyStart = max(0, liveStartBeforeTrim - update.trimmedTopRows - delta)
                    update.dirtyRowRange = dirtyStart..<bodyRows.count
                }

                liveWindowStart = max(0, bodyRows.count - rows)
                historyTotal = nextTotal
                if !pinnedTopRows.isEmpty || !pinnedBottomRows.isEmpty {
                    pinnedTopRows = []
                    pinnedBottomRows = []
                    update.pinnedBandsChanged = true
                }
                return update
            }
        }

        // Full rebuild from incoming scrollback + live rows.
        // Hydrate any carried opening backfill only when a full rebuild is actually needed.
        let hydratedGrid = grid.openingHistory.map { grid.includingOpeningHistory($0) } ?? grid
        let scrollbackKeep = max(0, maxRows - live.count)
        let scrollbackStart = max(0, hydratedGrid.scrollbackRows - scrollbackKeep)
        var combined = Self.buildRows(
            from: hydratedGrid.scrollbackSpans,
            rowRange: scrollbackStart..<hydratedGrid.scrollbackRows,
            columns: hydratedGrid.columns
        ).map { Self.clip($0, to: cols) }
        combined.append(contentsOf: live)
        if combined.count > maxRows {
            combined.removeFirst(combined.count - maxRows)
        }
        let hadPinned = !pinnedTopRows.isEmpty || !pinnedBottomRows.isEmpty
        mode = .primary
        surfaceID = grid.surfaceID
        renderEpoch = grid.renderEpoch
        columns = cols
        viewportRows = rows
        rowSpaceRevision = grid.rowSpaceRevision
        historyTotal = grid.historyRows
        pinnedTopRows = []
        pinnedBottomRows = []
        activeBands = TerminalPinnedBands()
        lastLiveRows = []
        lastLivePlainKeys = []
        lastLivePlainKeysColumns = 0
        bodyRows = combined
        liveWindowStart = max(0, bodyRows.count - rows)
        remoteScrollBackLines = nil
        return TerminalRowStoreUpdate(
            dirtyRowRange: 0..<bodyRows.count,
            pinnedBandsChanged: hadPinned,
            reset: true)
    }

    // MARK: - Alternate Screen (Stitched Canvas + Upward Prepend)

    private mutating func ingestAlternate(
        grid: CmuxGrid,
        cols: Int,
        rows: Int,
        live: [TerminalStyledRow],
        topPadding: Int,
        geometryChanged: Bool,
        preserveHistoryOnUnmatched: Bool
    ) -> TerminalRowStoreUpdate {
        remoteScrollBackLines = Self.detectRemoteScrollBackLines(in: live)
        liveTopPadding = topPadding
        if geometryChanged || bodyRows.isEmpty || lastLiveRows.count != live.count {
            return resetAlternate(grid: grid, cols: cols, rows: rows, live: live)
        }

        let nextMatchCols = min(cols, grid.columns)
        let oldPlain = cachedLastLivePlainKeys(forColumns: matchColumns)
        let newPlain = live.map { Self.rowMatchKey($0, columns: nextMatchCols) }
        if topPadding != lastLiveTopPadding {
            sourceColumns = nextMatchCols
            return realignAfterPaddingChange(old: oldPlain, new: newPlain, live: live)
                ?? ingestUnmatched(
                    grid: grid, cols: cols, rows: rows, live: live, newPlain: newPlain,
                    preserveHistory: preserveHistoryOnUnmatched)
        }
        if oldPlain == newPlain {
            // Only styles/cursor changed: patch in place without moving the canvas.
            return patchAlternateInPlace(live: live, plainKeys: newPlain, keyColumns: nextMatchCols)
        }
        sourceColumns = nextMatchCols

        if let detected = Self.detectShiftAndBands(
            old: oldPlain,
            new: newPlain,
            currentBands: activeBands,
            topPadding: topPadding)
        {
            return applyAlternateShift(
                shift: detected.shift,
                bands: detected.bands,
                live: live,
                newPlainKeys: newPlain)
        }

        let oldDock = Self.bottomInputDock(in: oldPlain)
        let newDock = Self.bottomInputDock(in: newPlain)
        let hasLiveDockChange = (oldDock?.rowCount ?? 0) != (newDock?.rowCount ?? 0)
            && (oldDock?.hasLiveDock == true || newDock?.hasLiveDock == true
                || (oldDock != nil && newDock != nil && oldDock?.ruleRow == newDock?.ruleRow))

        let oldEffectiveBands: TerminalPinnedBands
        let newEffectiveBands: TerminalPinnedBands
        if hasLiveDockChange, let newDockCount = newDock?.rowCount {
            let top = activeBands.top
            let oldB = max(activeBands.bottom, oldDock?.rowCount ?? 0)
            let newB = newDockCount
            if top + oldB <= oldPlain.count - 2, top + newB <= newPlain.count - 2 {
                oldEffectiveBands = TerminalPinnedBands(top: top, bottom: oldB)
                newEffectiveBands = TerminalPinnedBands(top: top, bottom: newB)
            } else {
                oldEffectiveBands = activeBands
                newEffectiveBands = activeBands
            }
        } else if activeBands.isEmpty {
            let between = TerminalPinnedBands.between(old: oldPlain, new: newPlain)
            let dockB = (oldDock != nil && newDock != nil
                && (oldDock?.ruleRow == newDock?.ruleRow || oldDock?.hasLiveDock == true || newDock?.hasLiveDock == true))
                ? (newDock?.rowCount ?? 0)
                : 0
            let b = max(between.bottom, dockB)
            let resolved = (between.top + b <= newPlain.count - 2)
                ? TerminalPinnedBands(top: between.top, bottom: b)
                : between
            oldEffectiveBands = resolved
            newEffectiveBands = resolved
        } else {
            let dockB = (oldDock != nil && newDock != nil
                && (oldDock?.ruleRow == newDock?.ruleRow || oldDock?.hasLiveDock == true || newDock?.hasLiveDock == true))
                ? (newDock?.rowCount ?? 0)
                : 0
            let b = max(activeBands.bottom, dockB)
            let resolved = (activeBands.top + b <= newPlain.count - 2)
                ? TerminalPinnedBands(top: activeBands.top, bottom: b)
                : activeBands
            oldEffectiveBands = activeBands
            newEffectiveBands = resolved
        }

        let oldBody = Self.sliceBody(oldPlain, bands: oldEffectiveBands)
        let newBody = Self.sliceBody(newPlain, bands: newEffectiveBands)
        var match = Self.matchAlternateShift(old: oldBody, new: newBody)
        if case .unmatched = match, hasLiveDockChange {
            let common = min(oldBody.count, newBody.count)
            if common >= 1, Array(oldBody.prefix(common)) == Array(newBody.prefix(common)) {
                match = .shift(0)
            }
        }

        switch match {
        case .shift(let shift) where shift != 0:
            return applyAlternateShift(
                shift: shift,
                bands: newEffectiveBands,
                live: live,
                newPlainKeys: newPlain)
        case .shift:
            if newEffectiveBands != activeBands && (!activeBands.isEmpty || hasLiveDockChange) {
                return applyAlternateShift(
                    shift: 0,
                    bands: newEffectiveBands,
                    live: live,
                    newPlainKeys: newPlain)
            }
            return patchAlternateInPlace(live: live, plainKeys: newPlain, keyColumns: nextMatchCols)
        case .ambiguous, .unmatched:
            // Before treating the frame as unmatched, try anchoring `newBody` directly against
            // the already-stitched `bodyRows` around `liveWindowStart` (recovers cleanly from
            // a skipped intermediate frame or a jump back into previously cached history).
            // Also try adapting `top` if a sticky top prompt header appeared or disappeared
            // across the jump.
            var candidateBandList: [TerminalPinnedBands] = [newEffectiveBands]
            let newStickyTop = Self.stickyTopHeaderRowCount(in: newPlain)
            if newStickyTop != newEffectiveBands.top,
               newStickyTop + newEffectiveBands.bottom <= newPlain.count - 2,
               !(newStickyTop == 0 && newEffectiveBands.top > 0 && Self.isPromptPrefixLine(newPlain.first ?? ""))
            {
                candidateBandList.append(TerminalPinnedBands(top: newStickyTop, bottom: newEffectiveBands.bottom))
            }
            for candidateBands in candidateBandList {
                let candidateBody = Self.sliceBody(newPlain, bands: candidateBands)
                if bodyRows.count > candidateBody.count,
                   let anchoredStart = Self.matchWindowStart(
                       newBody: candidateBody,
                       in: bodyRows,
                       columns: cols,
                       near: liveWindowStart)
                {
                    let deltaTop = candidateBands.top - activeBands.top
                    let shift = liveWindowStart - anchoredStart + deltaTop
                    if shift != 0 || candidateBands != activeBands {
                        return applyAlternateShift(
                            shift: shift,
                            bands: candidateBands,
                            live: live,
                            newPlainKeys: newPlain)
                    }
                    return patchAlternateInPlace(live: live, plainKeys: newPlain, keyColumns: nextMatchCols)
                }
            }
            return ingestUnmatched(
                grid: grid, cols: cols, rows: rows, live: live, newPlain: newPlain,
                preserveHistory: preserveHistoryOnUnmatched)
        }
    }

    /// Finds the transcript of a frame whose top padding changed in the stored canvas. Padding
    /// that comes or goes moves rows without a scroll, so the two screens cannot be compared.
    private mutating func realignAfterPaddingChange(
        old: [String],
        new: [String],
        live: [TerminalStyledRow]
    ) -> TerminalRowStoreUpdate? {
        let headerCount = max(0, activeBands.top - lastLiveTopPadding)
        let newDockCount = Self.bottomInputDock(in: new)?.rowCount ?? 0
        let dockChanged = newDockCount != (Self.bottomInputDock(in: old)?.rowCount ?? 0)
        let bands = TerminalPinnedBands(
            top: headerCount > 0 ? liveTopPadding + headerCount : 0,
            bottom: dockChanged && activeBands.bottom > 0 ? newDockCount : activeBands.bottom)
        let transcriptStart = max(liveTopPadding, bands.top)
        guard transcriptStart + bands.bottom <= new.count - 2,
              let anchoredStart = Self.matchWindowStart(
                  newBody: Array(new[transcriptStart..<(new.count - bands.bottom)]),
                  in: bodyRows,
                  columns: columns,
                  near: liveWindowStart)
        else { return nil }
        let windowStart = anchoredStart - (transcriptStart - bands.top)
        return applyAlternateShift(
            shift: liveWindowStart - windowStart + bands.top - activeBands.top,
            bands: bands,
            live: live,
            newPlainKeys: new)
    }

    /// Starts the canvas over from a frame nothing stored matches. With `preserveHistory` the user's
    /// scrolled canvas and its `lastLiveRows` anchor stay instead: moving `lastLiveRows` without
    /// `liveWindowStart` would stitch the next frame at the wrong offset.
    private mutating func ingestUnmatched(
        grid: CmuxGrid,
        cols: Int,
        rows: Int,
        live: [TerminalStyledRow],
        newPlain: [String],
        preserveHistory: Bool
    ) -> TerminalRowStoreUpdate {
        guard preserveHistory, bodyRows.count > visibleBodyRowCount else {
            var update = resetAlternate(grid: grid, cols: cols, rows: rows, live: live)
            update.unmatched = true
            return update
        }
        var update = TerminalRowStoreUpdate(unmatched: true)
        let nextTop = Array(live.prefix(activeBands.top))
        let nextBottom = activeBands.bottom > 0 ? Array(live.suffix(activeBands.bottom)) : []
        let keepTopUpdate = activeBands.top == 0
            || nextTop == pinnedTopRows
            || Self.stickyTopHeaderRowCount(in: newPlain) == activeBands.top
        let resolvedTop = keepTopUpdate ? nextTop : pinnedTopRows
        if resolvedTop != pinnedTopRows || nextBottom != pinnedBottomRows {
            pinnedTopRows = resolvedTop
            pinnedBottomRows = nextBottom
            update.pinnedBandsChanged = true
        }
        return update
    }

    private mutating func resetAlternate(
        grid: CmuxGrid,
        cols: Int,
        rows: Int,
        live: [TerminalStyledRow]
    ) -> TerminalRowStoreUpdate {
        let hadPinned = !pinnedTopRows.isEmpty || !pinnedBottomRows.isEmpty
        mode = .alternate
        surfaceID = grid.surfaceID
        renderEpoch = grid.renderEpoch
        columns = cols
        viewportRows = rows
        rowSpaceRevision = nil
        historyTotal = nil
        activeBands = TerminalPinnedBands()
        pinnedTopRows = []
        pinnedBottomRows = []
        bodyRows = live.map { Self.sanitizeBodyRow($0, columns: cols) }
        liveWindowStart = 0
        let keyCols = matchColumns
        setLastLiveRows(
            live,
            plainKeys: live.map { Self.rowMatchKey($0, columns: keyCols) },
            keyColumns: keyCols)
        lastLiveTopPadding = liveTopPadding
        return TerminalRowStoreUpdate(
            dirtyRowRange: 0..<bodyRows.count,
            pinnedBandsChanged: hadPinned,
            reset: true)
    }

    private mutating func patchAlternateInPlace(
        live: [TerminalStyledRow],
        plainKeys: [String],
        keyColumns: Int
    ) -> TerminalRowStoreUpdate {
        var update = TerminalRowStoreUpdate()
        let nextTop = Array(live.prefix(activeBands.top))
        let nextBottom = activeBands.bottom > 0 ? Array(live.suffix(activeBands.bottom)) : []
        if nextTop != pinnedTopRows || nextBottom != pinnedBottomRows {
            pinnedTopRows = nextTop
            pinnedBottomRows = nextBottom
            update.pinnedBandsChanged = true
        }
        let body = Self.sliceBody(live, bands: activeBands)
        let end = min(bodyRows.count, liveWindowStart + body.count)
        let isScrolledBack = distanceFromLiveBottom > 0 || remoteScrollBackLines != nil
        var firstDirty: Int?
        var lastDirty: Int?
        for offset in 0..<max(0, end - liveWindowStart) {
            let idx = liveWindowStart + offset
            let incoming = body[offset]
            let existing = bodyRows[idx]
            guard existing != incoming else { continue }
            let incomingKey = Self.rowMatchKey(incoming, columns: columns)
            let incomingIsBadge = Self.isTransientScrollIndicator(incomingKey)
            // Never stamp an ephemeral `↓ NN lines` scroll badge into `bodyRows`.
            if incomingIsBadge { continue }
            if incomingKey.isEmpty, isCoveredByBlankRow(existing, at: offset) { continue }
            if isScrolledBack {
                let existingKey = Self.rowMatchKey(existing, columns: columns)
                let existingIsBadge = Self.isTransientScrollIndicator(existingKey)
                let existingIsBlank = existingKey.isEmpty
                // While viewing history, keep captured transcript rows intact (only heal blanks/badges).
                if existingKey != incomingKey && !existingIsBadge && !existingIsBlank { continue }
            }
            bodyRows[idx] = incoming
            firstDirty = firstDirty ?? idx
            lastDirty = idx + 1
        }
        if let firstDirty, let lastDirty {
            update.dirtyRowRange = firstDirty..<lastDirty
        }
        setLastLiveRows(live, plainKeys: plainKeys, keyColumns: keyColumns)
        lastLiveTopPadding = liveTopPadding
        return update
    }

    private mutating func applyAlternateShift(
        shift: Int,
        bands: TerminalPinnedBands,
        live: [TerminalStyledRow],
        newPlainKeys: [String]
    ) -> TerminalRowStoreUpdate {
        var update = TerminalRowStoreUpdate()
        let staysAtLiveBottom = distanceFromLiveBottom == 0
            && (shift <= max(0, liveTopPadding - lastLiveTopPadding)
                || shift == bottomDockShrinkage(toPlainKeys: newPlainKeys))

        var topBandTargetAdjust = 0

        // If pinned bands were just discovered or dynamically grew/shrank (e.g. a TUI
        // sticky turn header like `> /compact` appearing/resizing mid-scroll, or a footer
        // expanding above a ticking status row), reconcile `bodyRows` cleanly so pinned
        // chrome never duplicates inside the scrolling canvas and real rows are never lost.
        if bands != activeBands {
            let deltaTop = bands.top - activeBands.top
            var removedAtLiveStart = 0
            let oldKeys = cachedLastLivePlainKeys(forColumns: matchColumns)
            let newKeys = newPlainKeys
            let oldStickyTop = Self.stickyTopHeaderRowCount(in: oldKeys)
            let oldDockRowCount = Self.bottomInputDock(in: oldKeys)?.rowCount ?? 0
            func wasTopChrome(_ r: Int) -> Bool {
                guard r < oldKeys.count else { return false }
                let oldText = oldKeys[r]
                let newText = r < newKeys.count ? newKeys[r] : ""
                return oldText == newText
                    || r < oldStickyTop
                    || Self.isTransientScrollIndicator(oldText)
            }
            func wasBottomChrome(_ r: Int) -> Bool {
                guard r < oldKeys.count else { return false }
                if oldDockRowCount > 0, r >= oldKeys.count - oldDockRowCount {
                    return true
                }
                let oldText = oldKeys[r]
                let newText = r < newKeys.count ? newKeys[r] : ""
                return oldText == newText
                    || Self.isTransientScrollIndicator(oldText)
                    || Self.isLiveSpinnerStatusRow(oldText)
                    || Self.isStepProgressHeaderRow(oldText)
            }
            if activeBands.isEmpty, bodyRows.count == lastLiveRows.count, liveWindowStart == 0 {
                // Only strip top rows that were ALREADY chrome on the previous frame; if a
                // sticky top header just appeared on this frame, `old[0..<bands.top]` were real
                // transcript rows that must remain at the top of `bodyRows`.
                var topChromeCount = 0
                while topChromeCount < bands.top, wasTopChrome(topChromeCount) {
                    topChromeCount += 1
                }
                var bottomChromeCount = 0
                while bottomChromeCount < bands.bottom {
                    let r = bodyRows.count - 1 - bottomChromeCount
                    guard r >= topChromeCount, wasBottomChrome(r) else { break }
                    bottomChromeCount += 1
                }
                let end = max(topChromeCount, bodyRows.count - bottomChromeCount)
                bodyRows = Array(bodyRows[topChromeCount..<min(end, bodyRows.count)])
                removedAtLiveStart = topChromeCount
            } else {
                if deltaTop > 0 {
                    var cursor = liveWindowStart
                    for r in activeBands.top..<bands.top {
                        guard cursor < bodyRows.count, r < oldKeys.count else { break }
                        let bodyKey = Self.rowMatchKey(bodyRows[cursor], columns: matchColumns)
                        if bodyKey == oldKeys[r], wasTopChrome(r) {
                            bodyRows.remove(at: cursor)
                            removedAtLiveStart += 1
                        } else {
                            cursor += 1
                        }
                    }
                }
                let deltaBottom = bands.bottom - activeBands.bottom
                if deltaBottom > 0 {
                    let oldBodyBase = liveWindowStart + max(0, deltaTop - removedAtLiveStart)
                    let newTopBodyLen = max(0, viewportRows - bands.top - activeBands.bottom)
                    let cutEnd = min(bodyRows.count, oldBodyBase + newTopBodyLen)
                    let cutStart = max(oldBodyBase, cutEnd - deltaBottom)
                    if cutStart < cutEnd {
                        var idx = cutEnd - 1
                        var lastRowIdx = viewportRows - activeBands.bottom - 1
                        while idx >= cutStart, lastRowIdx >= viewportRows - bands.bottom {
                            if lastRowIdx < oldKeys.count,
                               Self.rowMatchKey(bodyRows[idx], columns: columns) == oldKeys[lastRowIdx],
                               wasBottomChrome(lastRowIdx)
                            {
                                bodyRows.remove(at: idx)
                            }
                            idx -= 1
                            lastRowIdx -= 1
                        }
                    }
                }
            }
            topBandTargetAdjust = deltaTop - removedAtLiveStart
            update.pinnedTopOffsetAdjustment = topBandTargetAdjust
            activeBands = bands
            update.pinnedBandsChanged = true
        }

        let nextTop = Array(live.prefix(activeBands.top))
        let nextBottom = activeBands.bottom > 0 ? Array(live.suffix(activeBands.bottom)) : []
        if nextTop != pinnedTopRows || nextBottom != pinnedBottomRows {
            pinnedTopRows = nextTop
            pinnedBottomRows = nextBottom
            update.pinnedBandsChanged = true
        }

        let newBody = Self.sliceBody(live, bands: activeBands)
        let previousBodyCount = bodyRows.count
        let targetStart = liveWindowStart - shift + topBandTargetAdjust
        var newlyPrependedCount = 0

        if targetStart < 0 {
            let prependCount = -targetStart
            let prepended = newBody.prefix(min(prependCount, newBody.count)).map {
                Self.sanitizeBodyRow($0, columns: columns)
            }
            let padding = Array(repeating: TerminalStyledRow.empty, count: max(0, prependCount - prepended.count))
            bodyRows.insert(contentsOf: prepended + padding, at: 0)
            update.prependedTopRows = prependCount
            newlyPrependedCount = prependCount
            liveWindowStart = 0
        } else {
            liveWindowStart = targetStart
        }

        let requiredEnd = liveWindowStart + newBody.count
        if staysAtLiveBottom, remoteScrollBackLines == nil, bodyRows.count > requiredEnd {
            // A bottom dock that changed height left these rows. Nothing lies below the live bottom.
            bodyRows.removeSubrange(requiredEnd...)
        }
        let newlyAppendedStart: Int
        if requiredEnd > bodyRows.count {
            newlyAppendedStart = bodyRows.count
            let appendCount = requiredEnd - bodyRows.count
            bodyRows.append(contentsOf: Array(repeating: .empty, count: appendCount))
            update.appendedBottomRows = appendCount
        } else {
            newlyAppendedStart = bodyRows.count
        }

        // Write newly revealed rows unconditionally (sanitizing ephemeral scroll badges to
        // blank placeholders that heal when scrolled past), and preserve already-captured clean
        // transcript rows in the overlap region so ephemeral edge overlays (such as agy's
        // right-aligned `↓ NN lines` scroll badge or bottom-edge blanking) can never stamp
        // over real history rows that were already captured.
        // Exclude prompt-prefix lines (`> ...` / `❯ ...`) from `pinnedPlainSet` so a real
        // in-transcript user prompt matching the sticky top header is never treated as leaked chrome.
        let pinnedPlainSet = Set(
            (pinnedBottomRows.map { Self.rowMatchKey($0, columns: columns) }
                + pinnedTopRows.map { Self.rowMatchKey($0, columns: columns) }.filter { !Self.isPromptPrefixLine($0) })
                .filter { !$0.isEmpty })
        let lastBodyKey = newBody.last.map { Self.rowMatchKey($0, columns: columns) } ?? ""
        let hasTransientBadge = remoteScrollBackLines != nil
            || newBody.contains { Self.isTransientScrollIndicator(Self.rowMatchKey($0, columns: columns)) }
        let atLiveBottom = shift < 0
            && requiredEnd >= previousBodyCount
            && !Self.isTransientScrollIndicator(lastBodyKey)
            && !hasTransientBadge
        var hasSubstantiveOverlapMismatch = false
        if !atLiveBottom {
            for (offset, incoming) in newBody.enumerated() {
                let idx = liveWindowStart + offset
                if (shift > 0 && idx < newlyPrependedCount) || idx >= newlyAppendedStart { continue }
                let incomingKey = Self.rowMatchKey(incoming, columns: columns)
                if incomingKey.isEmpty || Self.isTransientScrollIndicator(incomingKey) { continue }
                let existingKey = Self.rowMatchKey(bodyRows[idx], columns: columns)
                if existingKey.isEmpty || Self.isTransientScrollIndicator(existingKey) { continue }
                if existingKey != incomingKey {
                    hasSubstantiveOverlapMismatch = true
                    break
                }
            }
        }
        var firstDirty: Int?
        var lastDirty: Int?
        for (offset, incoming) in newBody.enumerated() {
            let idx = liveWindowStart + offset
            let isNewlyPrepended = shift > 0 && idx < newlyPrependedCount
            let isNewlyAppended = idx >= newlyAppendedStart
            if isNewlyPrepended {
                firstDirty = firstDirty ?? idx
                lastDirty = idx + 1
                continue
            }
            let incomingKey = Self.rowMatchKey(incoming, columns: columns)
            let incomingIsBadge = Self.isTransientScrollIndicator(incomingKey)
            // Never stamp an ephemeral `↓ NN lines` / `Jump to bottom (click) ↓` scroll badge into
            // `bodyRows` (newly appended slots stay `.empty` and heal cleanly once scrolled past).
            if incomingIsBadge {
                continue
            }
            let existing = bodyRows[idx]
            if !isNewlyAppended, !hasSubstantiveOverlapMismatch, incomingKey.isEmpty,
               isCoveredByBlankRow(existing, at: offset),
               !pinnedPlainSet.contains(Self.rowMatchKey(existing, columns: columns))
            {
                continue
            }
            if isNewlyAppended {
                if existing != incoming {
                    bodyRows[idx] = incoming
                    firstDirty = firstDirty ?? idx
                    lastDirty = idx + 1
                }
                continue
            }
            if atLiveBottom || hasSubstantiveOverlapMismatch {
                // Live bottom is visible, or the stored canvas drifted out of alignment with
                // the live screen: accept the authoritative live rows atomically instead of
                // partially interleaving old and new offsets (which duplicates lines).
                if existing != incoming {
                    bodyRows[idx] = incoming
                    firstDirty = firstDirty ?? idx
                    lastDirty = idx + 1
                }
            } else {
                // Overlap with aligned history: keep an edge row temporarily blanked next to
                // an active scroll badge, while accepting every other real change cleanly.
                let existingKey = Self.rowMatchKey(existing, columns: columns)
                let existingIsBadge = Self.isTransientScrollIndicator(existingKey)
                let existingIsBlank = existingKey.isEmpty
                let incomingIsBlank = incomingKey.isEmpty
                let isBadgeAdjacentBlank = hasTransientBadge
                    && incomingIsBlank && !existingIsBlank
                    && offset >= max(0, newBody.count - 2)
                let existingIsLeakedChrome = pinnedPlainSet.contains(existingKey)
                    && !pinnedPlainSet.contains(incomingKey)
                let canOverwrite = !isBadgeAdjacentBlank
                    && (existingIsBadge
                        || existingIsBlank
                        || !incomingIsBlank
                        || existingIsLeakedChrome
                        || existingKey == incomingKey
                        || !hasTransientBadge)
                if canOverwrite, existing != incoming {
                    bodyRows[idx] = incoming
                    firstDirty = firstDirty ?? idx
                    lastDirty = idx + 1
                }
            }
        }

        let paddingInBody = max(0, max(liveTopPadding, lastLiveTopPadding) - activeBands.top)
        if paddingInBody > 0, shift < 0, liveWindowStart == -shift {
            // The rows just pushed out of the window start with what is left of its padding.
            let filler = bodyRows.prefix(min(paddingInBody, liveWindowStart))
                .prefix { Self.rowMatchKey($0, columns: columns).isEmpty }.count
            bodyRows.removeFirst(filler)
            liveWindowStart -= filler
            update.trimmedTopRows = filler
        }

        // Cap total stored canvas rows by trimming the end farthest from `liveWindowStart`.
        if bodyRows.count > maxRows {
            let excess = bodyRows.count - maxRows
            let distTop = liveWindowStart
            let distBottom = max(0, bodyRows.count - (liveWindowStart + newBody.count))
            if distTop >= distBottom {
                let trim = min(excess, liveWindowStart)
                if trim > 0 {
                    bodyRows.removeFirst(trim)
                    liveWindowStart -= trim
                    update.trimmedTopRows += trim
                }
                let remaining = bodyRows.count - maxRows
                if remaining > 0 {
                    bodyRows.removeLast(remaining)
                }
            } else {
                let trimBottom = min(excess, distBottom)
                if trimBottom > 0 {
                    bodyRows.removeLast(trimBottom)
                }
                let remaining = bodyRows.count - maxRows
                if remaining > 0 {
                    let trimTop = min(remaining, liveWindowStart)
                    bodyRows.removeFirst(trimTop)
                    liveWindowStart -= trimTop
                    update.trimmedTopRows += trimTop
                }
            }
        }

        if let firstDirty, let lastDirty {
            let clampedStart = max(0, min(bodyRows.count, firstDirty - update.trimmedTopRows))
            let clampedEnd = max(clampedStart, min(bodyRows.count, lastDirty - update.trimmedTopRows))
            if clampedStart < clampedEnd {
                update.dirtyRowRange = clampedStart..<clampedEnd
            }
        }
        setLastLiveRows(live, plainKeys: newPlainKeys, keyColumns: matchColumns)
        lastLiveTopPadding = liveTopPadding
        return update
    }

    // MARK: - Helpers

    private mutating func setLastLiveRows(
        _ rows: [TerminalStyledRow],
        plainKeys: [String],
        keyColumns: Int
    ) {
        lastLiveRows = rows
        lastLivePlainKeys = plainKeys
        lastLivePlainKeysColumns = keyColumns
    }

    private func cachedLastLivePlainKeys(forColumns targetColumns: Int) -> [String] {
        if lastLivePlainKeysColumns == targetColumns, lastLivePlainKeys.count == lastLiveRows.count {
            return lastLivePlainKeys
        }
        return lastLiveRows.map { Self.rowMatchKey($0, columns: targetColumns) }
    }

    /// Whether a blank screen row is padding, or was blank in the last frame counted from either end
    /// of the server grid. The transcript scrolls under such a row, which never erases a captured one.
    private func isCoveredByBlankRow(_ captured: TerminalStyledRow, at bodyOffset: Int) -> Bool {
        let row = activeBands.top + bodyOffset
        let useCachedKeys = lastLivePlainKeysColumns == columns && lastLivePlainKeys.count == lastLiveRows.count
        let staysBlank = [row, row - liveTopPadding + lastLiveTopPadding].contains { lastRow in
            guard lastLiveRows.indices.contains(lastRow) else { return false }
            return useCachedKeys
                ? lastLivePlainKeys[lastRow].isEmpty
                : Self.rowMatchKey(lastLiveRows[lastRow], columns: columns).isEmpty
        }
        guard row < liveTopPadding || staysBlank else { return false }
        let capturedKey = Self.rowMatchKey(captured, columns: columns)
        return !capturedKey.isEmpty && !Self.isTransientScrollIndicator(capturedKey)
    }

    /// How many rows the bottom input dock gave back to the transcript since the
    /// last frame. The transcript moves down by as many, which is no scroll.
    private func bottomDockShrinkage(toPlainKeys newPlainKeys: [String]) -> Int {
        let oldDockCount = Self.bottomInputDock(in: cachedLastLivePlainKeys(forColumns: matchColumns))?.rowCount ?? 0
        let newDockCount = Self.bottomInputDock(in: newPlainKeys)?.rowCount ?? 0
        return oldDockCount - newDockCount
    }

    private struct DetectedShiftAndBands {
        let shift: Int
        let bands: TerminalPinnedBands
    }

    /// Jointly detects a non-zero alternate-screen scroll shift and the active pinned top/bottom
    /// chrome bands on `(old, new)`.
    ///
    /// Unlike static one-shot `TerminalPinnedBands.between`, this handles:
    /// - Sticky top turn headers (e.g. `> /compact` + rule) that appear, change, or resize mid-scroll.
    /// - Footers containing ticking Swarm/Agent/clock rows above or below static chrome rows.
    /// - Large header+footer chrome that would otherwise outvote a smaller scrolling body at `delta == 0`.
    private static func detectShiftAndBands(
        old: [String],
        new: [String],
        currentBands: TerminalPinnedBands,
        topPadding: Int
    ) -> DetectedShiftAndBands? {
        let count = old.count
        guard count == new.count, count >= 4 else { return nil }
        let maxShift = max(12, count - 2)

        // Identify anchored bottom agent-CLI docks (input rule `────` + prompt `> `/`❯ ` plus
        // any live Braille spinner, `N/M steps` todo checklist, or queued-message rows directly
        // attached above it) so resizing footers can never cast shift votes or eject todo rows
        // into scrollable history.
        let oldDock = bottomInputDock(in: old)
        let newDock = bottomInputDock(in: new)
        let useDockBounds: Bool
        if let o = oldDock, let n = newDock,
           (o.ruleRow == n.ruleRow || o.hasLiveDock || n.hasLiveDock)
        {
            useDockBounds = (count - o.rowCount) >= 2 && (count - n.rowCount) >= 2
        } else {
            useDockBounds = false
        }
        let oldDockBottom = useDockBounds ? (oldDock?.rowCount ?? 0) : 0
        let newDockBottom = useDockBounds ? (newDock?.rowCount ?? 0) : 0
        let oldScrollEnd = count - oldDockBottom
        let newScrollEnd = count - newDockBottom

        let oldUnique = uniqueNonBlankNonBadgeRows(Array(old.prefix(oldScrollEnd)))
        let newUnique = uniqueNonBlankNonBadgeRows(Array(new.prefix(newScrollEnd)))
        var votes: [Int: Int] = [:]
        for (text, oldIdx) in oldUnique {
            guard let newIdx = newUnique[text] else { continue }
            let delta = newIdx - oldIdx
            guard delta != 0, abs(delta) <= maxShift else { continue }
            votes[delta, default: 0] += 1
        }

        let ranked = votes.sorted {
            $0.value != $1.value ? $0.value > $1.value : abs($0.key) < abs($1.key)
        }
        let rawNewStickyTopForEstimate = stickyTopHeaderRowCount(in: new)
        let estimatedBodyCount = max(
            2,
            count - max(currentBands.top, rawNewStickyTopForEstimate) - max(currentBands.bottom, newDockBottom))
        let candidateShift: Int
        let candidateVotes: Int
        if let best = ranked.first, best.value >= 2 {
            let runnerUp = ranked.dropFirst().first?.value ?? 0
            guard best.value - runnerUp >= 2 else { return nil }
            candidateShift = best.key
            candidateVotes = best.value
        } else if estimatedBodyCount <= 8 {
            // Small keyboard-shrunk viewport fallback: allow 1 unique substantive line with no rivals.
            let oldSub = uniqueSubstantiveRows(Array(old.prefix(oldScrollEnd)))
            let newSub = uniqueSubstantiveRows(Array(new.prefix(newScrollEnd)))
            var subVotes: [Int: Int] = [:]
            for (text, oldIdx) in oldSub {
                guard !isTransientScrollIndicator(text), let newIdx = newSub[text] else { continue }
                let delta = newIdx - oldIdx
                guard delta != 0, abs(delta) <= maxShift else { continue }
                subVotes[delta, default: 0] += 1
            }
            guard subVotes.count == 1, let only = subVotes.first else { return nil }
            candidateShift = only.key
            candidateVotes = only.value
        } else {
            return nil
        }

        // Detect sticky top prompt headers (`> prompt` + `────` rule) in `old` and `new`,
        // guarding against real transcript prompts that shift intact as a unit with the body.
        let rawOldStickyTop = stickyTopHeaderRowCount(in: old)
        let rawNewStickyTop = rawNewStickyTopForEstimate
        let oldStickyTop: Int
        if rawOldStickyTop > 0, candidateShift > 0, rawOldStickyTop + candidateShift <= newScrollEnd,
           (0..<rawOldStickyTop).allSatisfy({ old[$0] == new[$0 + candidateShift] })
        {
            oldStickyTop = 0
        } else {
            oldStickyTop = rawOldStickyTop
        }
        let newStickyTop: Int
        if rawNewStickyTop > 0, currentBands.top != rawNewStickyTop,
           candidateShift < 0, rawNewStickyTop - candidateShift <= oldScrollEnd,
           (0..<rawNewStickyTop).allSatisfy({ old[$0 - candidateShift] == new[$0] })
        {
            newStickyTop = 0
        } else {
            newStickyTop = rawNewStickyTop
        }

        // Find the outermost rows that actually shifted by `candidateShift`.
        // Skip rows inside a detected sticky top header so a 1-line in-transcript user prompt
        // scrolling into or out of the sticky top banner can never collapse `bands.top` to 0.
        // Prefer strict pairs where both endpoints changed (`old[oldIdx] != new[oldIdx]`
        // and `old[newIdx] != new[newIdx]`) so stationary chrome rows (such as repeated
        // horizontal rules `────` in sticky headers or footers) can never pull the scroll
        // boundary into a pinned band when a transcript rule scrolls past.
        var movedOldMin = Int.max
        var movedOldMax = Int.min
        for oldIdx in oldStickyTop..<oldScrollEnd {
            let newIdx = oldIdx + candidateShift
            guard (newStickyTop..<newScrollEnd).contains(newIdx) else { continue }
            let text = old[oldIdx]
            guard !text.allSatisfy(\.isWhitespace),
                  !isTransientScrollIndicator(text),
                  new[newIdx] == text,
                  old[oldIdx] != new[oldIdx] && old[newIdx] != new[newIdx]
            else { continue }
            movedOldMin = min(movedOldMin, oldIdx)
            movedOldMax = max(movedOldMax, oldIdx)
        }
        if movedOldMin > movedOldMax {
            for oldIdx in oldStickyTop..<oldScrollEnd {
                let newIdx = oldIdx + candidateShift
                guard (newStickyTop..<newScrollEnd).contains(newIdx) else { continue }
                let text = old[oldIdx]
                guard !text.allSatisfy(\.isWhitespace),
                      !isTransientScrollIndicator(text),
                      new[newIdx] == text,
                      old[oldIdx] != new[oldIdx] || old[newIdx] != new[newIdx]
                else { continue }
                movedOldMin = min(movedOldMin, oldIdx)
                movedOldMax = max(movedOldMax, oldIdx)
            }
        }
        guard movedOldMin <= movedOldMax else { return nil }

        let movedNewMin = movedOldMin + candidateShift
        let movedNewMax = movedOldMax + candidateShift
        let scrollTopLimit = min(movedOldMin, movedNewMin)
        let scrollBottomLimit = max(movedOldMax, movedNewMax) + 1
        let newScrollBottomLimit = min(newScrollEnd, movedNewMax + 1)
        guard scrollBottomLimit - scrollTopLimit >= 2 else { return nil }

        // Reject localized lower-screen edits when a large stationary transcript sits above the
        // moving slice (without a sticky top header), which would otherwise promote the upper
        // transcript into `pinnedTopRows`.
        if newStickyTop == 0 {
            let unpinnedStart = min(currentBands.top, movedNewMin)
            var stationaryAbove = 0
            if unpinnedStart < movedNewMin {
                for r in unpinnedStart..<movedNewMin {
                    let text = old[r]
                    if !text.allSatisfy(\.isWhitespace),
                       !isTransientScrollIndicator(text),
                       new[r] == text
                    {
                        stationaryAbove += 1
                    }
                }
            }
            if stationaryAbove > max(4, candidateVotes) {
                return nil
            }
        }

        // Reject in-place local edits surrounded/interleaved by stationary interior rows.
        var interiorStationary = 0
        if scrollTopLimit + 1 < scrollBottomLimit - 1 {
            for r in (scrollTopLimit + 1)..<(scrollBottomLimit - 1) {
                let text = old[r]
                guard !text.allSatisfy(\.isWhitespace),
                      !isTransientScrollIndicator(text),
                      new[r] == text
                else { continue }
                let agreesWithShift = (r - candidateShift >= 0 && r - candidateShift < oldScrollEnd && old[r - candidateShift] == text)
                    || (r + candidateShift >= 0 && r + candidateShift < newScrollEnd && new[r + candidateShift] == text)
                if !agreesWithShift {
                    interiorStationary += 1
                }
            }
        }
        guard interiorStationary < max(2, candidateVotes) else { return nil }

        // Validate overlap agreement across the moving scroll band so coincidental matches cannot forge a shift.
        var totalOverlap = 0
        var matchingOverlap = 0
        for oldIdx in scrollTopLimit..<min(scrollBottomLimit, oldScrollEnd) {
            let newIdx = oldIdx + candidateShift
            guard (scrollTopLimit..<min(scrollBottomLimit, newScrollEnd)).contains(newIdx) else { continue }
            if oldIdx < oldStickyTop || newIdx < newStickyTop { continue }
            let o = old[oldIdx]
            let n = new[newIdx]
            if isTransientScrollIndicator(o) || isTransientScrollIndicator(n) { continue }
            if o.allSatisfy(\.isWhitespace) && n.allSatisfy(\.isWhitespace) { continue }
            totalOverlap += 1
            if o == n { matchingOverlap += 1 }
        }
        guard matchingOverlap >= 1 else { return nil }
        if totalOverlap <= 2 {
            guard matchingOverlap == totalOverlap else { return nil }
        } else {
            guard matchingOverlap * 3 >= totalOverlap * 2 else { return nil }
        }

        func isStationaryChrome(_ r: Int, inExistingBand: Bool) -> Bool {
            let text = old[r]
            guard !text.allSatisfy(\.isWhitespace),
                  !isTransientScrollIndicator(text),
                  new[r] == text
            else { return false }
            if inExistingBand { return true }
            // Only disqualify a newly discovered edge row if its shifted counterpart
            // actually moved inside `[scrollTopLimit, scrollBottomLimit)` so two
            // stationary chrome rows (like `────` rules spaced 2 rows apart in a
            // footer) never disqualify each other on `shift == ±2`.
            let srcIdx = r - candidateShift
            if (scrollTopLimit..<min(scrollBottomLimit, oldScrollEnd)).contains(srcIdx),
               old[srcIdx] == text, old[srcIdx] != new[srcIdx]
            {
                return false
            }
            let dstIdx = r + candidateShift
            if (scrollTopLimit..<min(scrollBottomLimit, newScrollEnd)).contains(dstIdx),
               new[dstIdx] == text, old[dstIdx] != new[dstIdx]
            {
                return false
            }
            return true
        }

        // Compute `newTop` in `0...movedNewMin`:
        // - If `new` has an explicit sticky top prompt header (`> prompt` + `────`) above
        //   `movedNewMin`, its closing rule marks the exact bottom of the top band so a shrinking
        //   header (e.g. 3 -> 2) drops freed rows back to the body immediately and a transcript
        //   rule directly underneath cannot be swallowed into `pinnedTopRows`.
        // - Otherwise include contiguous stationary top chrome starting below the padding (never
        //   jumping over non-stationary transcript/spinner/badge rows).
        var newTop: Int
        if newStickyTop > 0, newStickyTop <= movedNewMin {
            newTop = newStickyTop
        } else {
            var stationaryTop = 0
            if movedNewMin > 0 {
                var r = topPadding
                if !isStationaryChrome(0, inExistingBand: 0 < currentBands.top),
                   movedNewMin >= 3,
                   !isLiveSpinnerStatusRow(old[0]), !isLiveSpinnerStatusRow(new[0]),
                   !isTransientScrollIndicator(old[0]), !isTransientScrollIndicator(new[0]),
                   isStationaryChrome(1, inExistingBand: 1 < currentBands.top),
                   isStationaryChrome(2, inExistingBand: 2 < currentBands.top)
                {
                    r = 1
                }
                while r < movedNewMin {
                    if isLiveSpinnerStatusRow(old[r]) || isLiveSpinnerStatusRow(new[r])
                        || isTransientScrollIndicator(old[r]) || isTransientScrollIndicator(new[r])
                    {
                        break
                    }
                    if isStationaryChrome(r, inExistingBand: r < currentBands.top) {
                        stationaryTop = r + 1
                        r += 1
                    } else if old[r].allSatisfy(\.isWhitespace) && new[r].allSatisfy(\.isWhitespace),
                              r + 1 < movedNewMin,
                              isStationaryChrome(r + 1, inExistingBand: (r + 1) < currentBands.top),
                              r < max(currentBands.top, 4)
                    {
                        r += 1
                    } else {
                        break
                    }
                }
            }
            newTop = stationaryTop
            if newTop == 0, currentBands.top > 0, currentBands.top <= movedNewMin,
               isPromptPrefixLine(new[0])
            {
                newTop = currentBands.top
            }
        }

        let maxAllowedBottom = max(0, count - newScrollBottomLimit)
        var newBottom: Int
        if useDockBounds && oldDockBottom != newDockBottom {
            // The anchored bottom dock explicitly grew or shrank (e.g. agy todo list or
            // queued-message dock expanded/collapsed): track `newDockBottom` directly so a
            // collapsing todo list immediately releases uncovered rows back to `bodyRows`.
            newBottom = min(maxAllowedBottom, newDockBottom)
        } else {
            newBottom = min(maxAllowedBottom, max(newDockBottom, min(currentBands.bottom, count - scrollBottomLimit)))
        }
        if oldDockBottom == newDockBottom, scrollBottomLimit < count {
            for r in stride(from: count - 1, through: scrollBottomLimit, by: -1)
                where isStationaryChrome(r, inExistingBand: count - r <= currentBands.bottom)
            {
                newBottom = max(newBottom, count - r)
            }
            // Absorb dynamic Braille-spinner status rows sitting directly above the pinned
            // bottom chrome (e.g. `⠏ 5/6 steps · Running command... 8s     ↓ 51 lines` whose
            // spinner, timer, and `↓ NN lines` counter mutate on every scroll frame). Leave
            // standalone `↓ NN lines` overlays in the body so overlap healing preserves the
            // underlying transcript row without shifting `pinnedBottomRows.count`.
            while newBottom < count - scrollBottomLimit {
                let r = count - newBottom - 1
                guard r >= scrollBottomLimit else { break }
                if isLiveSpinnerStatusRow(old[r]) || isLiveSpinnerStatusRow(new[r])
                    || isStepProgressHeaderRow(old[r]) || isStepProgressHeaderRow(new[r])
                {
                    newBottom += 1
                } else {
                    break
                }
            }
        }

        let bands: TerminalPinnedBands
        if newTop + newBottom <= count - 2 {
            bands = TerminalPinnedBands(top: newTop, bottom: newBottom)
        } else if currentBands.top + currentBands.bottom <= count - 2 {
            bands = currentBands
        } else {
            bands = TerminalPinnedBands()
        }
        return DetectedShiftAndBands(shift: candidateShift, bands: bands)
    }

    /// Public shift helper for remote-wheel crediting (`CmuxWheel`) on alternate-screen TUIs
    /// whose pinned header/footer chrome would otherwise outvote the scrolling body at delta 0.
    static func detectAlternateScrollShift(old: [String], new: [String], maximumShift: Int) -> Int? {
        let normalizedOld = old.map { stripTrailingScrollbarGlyph($0) }
        let normalizedNew = new.map { stripTrailingScrollbarGlyph($0) }
        guard let detected = detectShiftAndBands(
                  old: normalizedOld, new: normalizedNew, currentBands: TerminalPinnedBands(), topPadding: 0),
              abs(detected.shift) <= maximumShift
        else { return nil }
        return detected.shift
    }

    private static func uniqueNonBlankNonBadgeRows(_ rows: [String]) -> [String: Int] {
        var seen: [String: Int] = [:]
        var repeated: Set<String> = []
        for (index, raw) in rows.enumerated() {
            guard !raw.allSatisfy(\.isWhitespace), !isTransientScrollIndicator(raw) else { continue }
            if seen[raw] != nil {
                repeated.insert(raw)
            } else {
                seen[raw] = index
            }
        }
        return seen.filter { !repeated.contains($0.key) }
    }

    private static func isScrollBadgePhrase(_ phrase: Substring) -> Bool {
        guard !phrase.isEmpty, phrase.count <= 48 else { return false }
        if phrase.hasPrefix("↓") || phrase.hasPrefix("↑") {
            let rest = phrase.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
            guard !rest.isEmpty else { return false }
            return rest.contains("line") || rest.contains("scroll") || rest.contains("more")
                || rest.contains("below") || rest.contains("above") || rest.contains("bottom")
                || rest.contains("jump")
        }
        if phrase.hasSuffix("↓") || phrase.hasSuffix("↑") {
            let body = phrase.dropLast().trimmingCharacters(in: .whitespaces).lowercased()
            guard !body.isEmpty else { return false }
            return body.contains("jump to bottom") || body.contains("scroll to bottom")
                || body.contains("jump to top") || body.contains("scroll to top")
                || body.contains("lines below") || body.contains("lines above")
                || body.contains("more lines")
        }
        return false
    }

    /// Returns true when the bottom portion of a terminal viewport shows a
    /// scrolled-up badge such as `↓ 56 lines`, `↓ 51 lines · 3 turns`,
    /// `Jump to bottom ↓`, or `123 lines · 4 turns` (`agy` / other TUIs).
    static func hasScrollDownIndicator(in viewportText: String) -> Bool {
        let nonEmpty = viewportText
            .split(whereSeparator: \.isNewline)
            .reversed()
            .prefix(8)
        for line in nonEmpty {
            let text = String(line)
            if text.contains("↓"), isTransientScrollIndicator(text) {
                return true
            }
            let lower = text.lowercased()
            if (lower.contains("line") && lower.contains("turn"))
                || lower.contains("scroll to bottom")
                || lower.contains("jump to bottom")
            {
                return true
            }
        }
        return false
    }

    /// Detects ephemeral TUI scroll-position badges painted inside or right above the footer,
    /// including both standalone badges (`↓ 56 lines`, `↑ 12 lines`, `↓ Scroll to bottom`,
    /// `Jump to bottom (click) ↓`) and composite status+scroll rows
    /// (`⠏ 5/6 steps · Running command... 8s          ↓ 51 lines`).
    static func isTransientScrollIndicator(_ plainText: String) -> Bool {
        let trimmed = stripTrailingScrollbarGlyph(plainText).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        if isScrollBadgePhrase(trimmed[...]) {
            return true
        }
        var searchEnd = trimmed.endIndex
        while let arrowIdx = trimmed[..<searchEnd].lastIndex(where: { $0 == "↓" || $0 == "↑" }) {
            let suffix = trimmed[arrowIdx...]
            if isScrollBadgePhrase(suffix) {
                let before = trimmed[..<arrowIdx]
                if before.hasSuffix("  ") {
                    return true
                }
                if before.hasSuffix(" ") {
                    let afterArrow = suffix.dropFirst().trimmingCharacters(in: .whitespaces)
                    if afterArrow.first?.isNumber == true {
                        return true
                    }
                }
            }
            searchEnd = arrowIdx
        }
        return false
    }

    /// Parses the downward scroll-back line count from a TUI scroll indicator row
    /// (e.g. `↓ 51 lines` -> `51`, `⠏ 5/6 steps ... ↓ 12 lines` -> `12`,
    /// `↓ Scroll to bottom` -> `1`, `Jump to bottom (click) ↓` -> `1`).
    /// Returns `nil` for upward indicators or normal text.
    static func downwardScrollIndicatorLines(_ plainText: String) -> Int? {
        let trimmed = stripTrailingScrollbarGlyph(plainText).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        func parseDownward(_ phrase: Substring) -> Int? {
            guard isScrollBadgePhrase(phrase) else { return nil }
            let rest: String
            if phrase.hasPrefix("↓") {
                rest = phrase.dropFirst().trimmingCharacters(in: .whitespaces)
            } else if phrase.hasSuffix("↓") {
                rest = phrase.dropLast().trimmingCharacters(in: .whitespaces)
            } else {
                return nil
            }
            var digits = ""
            for ch in rest {
                if ch.isNumber {
                    digits.append(ch)
                } else if !digits.isEmpty {
                    break
                } else {
                    break
                }
            }
            if let value = Int(digits), value > 0 { return value }
            return 1
        }
        if let count = parseDownward(trimmed[...]) {
            return count
        }
        var searchEnd = trimmed.endIndex
        while let arrowIdx = trimmed[..<searchEnd].lastIndex(of: "↓") {
            let suffix = trimmed[arrowIdx...]
            if let count = parseDownward(suffix) {
                let before = trimmed[..<arrowIdx]
                if before.hasSuffix("  ") { return count }
                if before.hasSuffix(" ") {
                    let afterArrow = suffix.dropFirst().trimmingCharacters(in: .whitespaces)
                    if afterArrow.first?.isNumber == true { return count }
                }
            }
            searchEnd = arrowIdx
        }
        return nil
    }

    private static func detectRemoteScrollBackLines(in rows: [TerminalStyledRow]) -> Int? {
        for row in rows.reversed() {
            if let count = downwardScrollIndicatorLines(row.plainText) {
                return count
            }
        }
        return nil
    }

    private static func sanitizeBodyRow(_ row: TerminalStyledRow, columns: Int) -> TerminalStyledRow {
        let key = rowMatchKey(row, columns: columns)
        if isTransientScrollIndicator(key) {
            return .empty
        }
        return row
    }

    @inline(__always)
    private static func isRightEdgeScrollbarScalar(_ value: UInt32) -> Bool {
        switch value {
        case 0x2502, 0x2503, 0x2588...0x2593, 0x2595:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isBoxBorderLeadingScalar(_ value: UInt32) -> Bool {
        switch value {
        case 0x2502, 0x2503, 0x250C, 0x250F, 0x2514, 0x2517, 0x251C, 0x2523,
             0x2551, 0x2554, 0x255A, 0x2560, 0x256D, 0x2570:
            return true
        default:
            return false
        }
    }

    private static func startsWithBoxBorder(_ text: String, end: String.Index) -> Bool {
        let utf8 = text.utf8
        var idx = utf8.startIndex
        while idx < end {
            let b = utf8[idx]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                idx = utf8.index(after: idx)
                continue
            }
            if b < 0x80 {
                return false
            }
            guard let firstNonSpace = text[idx..<end].first(where: { !$0.isWhitespace }),
                  let scalar = firstNonSpace.unicodeScalars.first
            else { return false }
            return isBoxBorderLeadingScalar(scalar.value)
        }
        return false
    }

    private static func stripTrailingScrollbarGlyph(_ text: String) -> String {
        stripTrailingScrollbarGlyph(text, upTo: text.endIndex)
    }

    private static func stripTrailingScrollbarGlyph(_ text: String, upTo limit: String.Index) -> String {
        let utf8 = text.utf8
        let start = utf8.startIndex
        var end = limit
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 {
                end = prev
            } else {
                break
            }
        }
        guard end > start else { return "" }
        let lastByte = utf8[utf8.index(before: end)]
        if lastByte >= 0x80 {
            let scalars = text.unicodeScalars
            let lastScalarIdx = scalars.index(before: end)
            let scalar = scalars[lastScalarIdx]
            if isRightEdgeScrollbarScalar(scalar.value) {
                let precededBySpaceOrRule: Bool
                if lastScalarIdx == start {
                    precededBySpaceOrRule = true
                } else {
                    let prevByte = utf8[utf8.index(before: lastScalarIdx)]
                    if prevByte == 0x20 || prevByte == 0x09 || prevByte == 0x0A || prevByte == 0x0D || prevByte == 0x0B || prevByte == 0x0C {
                        precededBySpaceOrRule = true
                    } else if prevByte < 0x80 {
                        precededBySpaceOrRule = false
                    } else {
                        let prevChar = text[text.index(before: lastScalarIdx)]
                        precededBySpaceOrRule = prevChar.isWhitespace
                            || prevChar == "─" || prevChar == "━" || prevChar == "═"
                            || prevChar == "┄" || prevChar == "┅" || prevChar == "┈" || prevChar == "┉"
                    }
                }
                if precededBySpaceOrRule, !startsWithBoxBorder(text, end: lastScalarIdx) {
                    end = lastScalarIdx
                    while end > start {
                        let prev = utf8.index(before: end)
                        let b = utf8[prev]
                        if b == 0x20 || b == 0x09 {
                            end = prev
                        } else {
                            break
                        }
                    }
                }
            }
        }
        if end == text.endIndex {
            return text
        }
        return String(text[..<end])
    }

    /// Normalizes a row's plain text for shift/chrome matching by stripping trailing spaces and
    /// any right-edge TUI scrollbar cell (e.g. `agy`'s vertical thumb/track at `col = columns - 1`)
    /// so moving scrollbar thumbs never break row equality across frames.
    static func rowMatchKey(_ row: TerminalStyledRow, columns: Int) -> String {
        guard !row.runs.isEmpty else { return "" }
        let plain = row.plainText
        var limit = plain.endIndex
        if columns >= 8,
           let lastRun = row.runs.last,
           lastRun.column + lastRun.width == columns,
           lastRun.width == 1,
           let firstScalar = lastRun.text.unicodeScalars.first,
           lastRun.text.unicodeScalars.index(after: lastRun.text.unicodeScalars.startIndex) == lastRun.text.unicodeScalars.endIndex,
           isRightEdgeScrollbarScalar(firstScalar.value) || firstScalar.value == 0x20
        {
            if !startsWithBoxBorder(plain, end: limit) {
                let utf8 = plain.utf8
                let lastUTF8 = lastRun.text.utf8
                if utf8.count >= lastUTF8.count {
                    let candidate = utf8.index(limit, offsetBy: -lastUTF8.count)
                    if utf8[candidate..<limit].elementsEqual(lastUTF8) {
                        limit = candidate
                    }
                }
            }
        }
        return stripTrailingScrollbarGlyph(plain, upTo: limit)
    }

    private static func isPromptPrefixLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("> ") || trimmed.hasPrefix("❯ ") || trimmed == ">" || trimmed == "❯"
    }

    private static func isHorizontalRule(_ text: String) -> Bool {
        let trimmed = stripTrailingScrollbarGlyph(text).trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 8 else { return false }
        return trimmed.allSatisfy { ch in
            ch == "─" || ch == "━" || ch == "═" || ch == "┄" || ch == "┅" || ch == "┈" || ch == "┉"
        }
    }

    private var matchColumns: Int {
        sourceColumns > 0 ? min(columns, sourceColumns) : columns
    }

    /// Detects an alt-screen TUI sticky top input prompt header (e.g. `agy`'s `> <prompt>` +
    /// horizontal rule `────` shown at rows `0...r` whenever scrolled up into a turn).
    /// Leading blank padding rows (added when bottom-aligning a shorter alternate-screen
    /// server grid inside a taller phone viewport) are skipped so the sticky header stays
    /// detected instead of leaking into `bodyRows`.
    /// For multi-line prompts (`r - start >= 2`), intermediate rows must be indented continuations
    /// so unrelated transcript lines above a `────` separator are never latched as chrome.
    static func stickyTopHeaderRowCount(in rows: [String]) -> Int {
        var start = 0
        while start < rows.count, rows[start].allSatisfy(\.isWhitespace) {
            start += 1
        }
        guard rows.count - start >= 4, isPromptPrefixLine(rows[start]) else { return 0 }
        let maxRuleRow = min(start + 5, rows.count - 3)
        guard maxRuleRow >= start + 1 else { return 0 }
        for r in (start + 1)...maxRuleRow {
            if isHorizontalRule(rows[r]) {
                return r + 1
            }
            if rows[r].allSatisfy(\.isWhitespace) {
                return 0
            }
            if !rows[r].hasPrefix("  ") && !rows[r].hasPrefix("\t") {
                return 0
            }
        }
        return 0
    }

    /// Detects a live in-progress Braille spinner status bar (e.g. `⠋ 5/6 steps · Running command... 8s`).
    private static func isLiveSpinnerStatusRow(_ plainText: String) -> Bool {
        let trimmed = plainText.trimmingCharacters(in: .whitespaces)
        guard let scalar = trimmed.unicodeScalars.first else { return false }
        return (0x2800...0x28FF).contains(scalar.value)
    }

    /// Detects a live or completed agent-CLI step-progress header (e.g. `⣿  0/5 steps · ...`,
    /// `✓ 5/5 steps · ...`, or `0/5 steps · ...`).
    static func isStepProgressHeaderRow(_ plainText: String) -> Bool {
        if isLiveSpinnerStatusRow(plainText) { return true }
        var slice = plainText.trimmingCharacters(in: .whitespaces)[...]
        guard !slice.isEmpty else { return false }
        if let first = slice.first, checklistStatusGlyphs.contains(first) || first == "▸" || first == "▾" {
            slice = slice.dropFirst().drop(while: \.isWhitespace)
        }
        let doneDigits = slice.prefix(while: \.isNumber)
        guard !doneDigits.isEmpty, doneDigits.count <= 3 else { return false }
        let afterDone = slice.dropFirst(doneDigits.count)
        guard afterDone.first == "/" else { return false }
        let totalDigits = afterDone.dropFirst().prefix(while: \.isNumber)
        guard !totalDigits.isEmpty, totalDigits.count <= 3 else { return false }
        let rest = afterDone.dropFirst(1 + totalDigits.count).drop(while: \.isWhitespace).lowercased()
        return rest.hasPrefix("step")
    }

    private static let checklistStatusGlyphs: Set<Character> = [
        "●", "○", "✓", "✔", "✗", "✕", "×", "⊘", "–", "•", "◉", "◎", "◌", "◐", "◑", "◒", "◓",
    ]

    private static func isChecklistItemRow(_ plainText: String) -> Bool {
        let trimmed = plainText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        var rest = trimmed[...]
        if let first = rest.first, first == "└" || first == "╰" || first == "├" {
            rest = rest.dropFirst().drop(while: \.isWhitespace)
            guard let glyph = rest.first else { return false }
            if checklistStatusGlyphs.contains(glyph)
                || glyph.unicodeScalars.first.map({ (0x2800...0x28FF).contains($0.value) }) == true
            {
                return true
            }
            return false
        }
        // Indented step rows (`  ○ Run Round 8C...`) carry at least one leading space.
        guard plainText.first?.isWhitespace == true, let glyph = rest.first else { return false }
        if checklistStatusGlyphs.contains(glyph)
            || glyph.unicodeScalars.first.map({ (0x2800...0x28FF).contains($0.value) }) == true
        {
            let afterGlyph = rest.dropFirst()
            return afterGlyph.first?.isWhitespace == true
        }
        return false
    }

    private static func isChecklistContinuationRow(_ plainText: String) -> Bool {
        guard plainText.hasPrefix("    ") else { return false }
        let trimmed = plainText.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && !isHorizontalRule(trimmed) && !isPromptPrefixLine(trimmed)
    }

    private static func isQueuedMessageSubRow(_ plainText: String) -> Bool {
        let trimmed = plainText.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "└" || first == "╰" else { return false }
        let after = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
        guard !after.isEmpty else { return false }
        // Distinguish queued-message status sub-lines (`└ Sending to agent...`, `└ Queued...`)
        // from checklist step rows (`└ ● Build...`).
        if let glyph = after.first, checklistStatusGlyphs.contains(glyph) { return false }
        return true
    }

    private static func isQueuedMessageRow(_ plainText: String) -> Bool {
        let trimmed = plainText.trimmingCharacters(in: .whitespaces)
        let prefixes = ["▸ ", "▶ ", "▹ ", "► ", "› ", "‣ "]
        guard let prefix = prefixes.first(where: { trimmed.hasPrefix($0) }) else { return false }
        let after = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces).lowercased()
        if after.hasPrefix("thought") || after.hasPrefix("thinking") { return false }
        return !after.isEmpty
    }

    struct BottomInputDock: Equatable, Sendable {
        /// Row index of the input box's top horizontal rule `────`.
        let ruleRow: Int
        /// Total bottom rows belonging to the dock (`rows.count - dockTop`).
        let rowCount: Int
        /// True when a live spinner, `N/M steps` todo checklist, or queued-message sub-line
        /// (`└ Sending to agent...`) sits directly above `ruleRow`.
        let hasLiveDock: Bool
    }

    /// Detects an agent-CLI bottom input dock (`────` + `> `/`❯ ` prompt box plus any live
    /// Braille spinner, `N/M steps` todo-list checklist, and queued-message rows attached
    /// directly above the input rule).
    static func bottomInputDock(in rows: [String]) -> BottomInputDock? {
        let count = rows.count
        guard count >= 4 else { return nil }
        let lastNonBlank = rows.lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }) ?? (count - 1)
        let effectiveCount = max(4, lastNonBlank + 1)
        let minRuleRow = max(2, effectiveCount - max(16, (effectiveCount * 2) / 3))
        guard minRuleRow <= count - 2 else { return nil }

        var foundRuleRow: Int?
        for r in stride(from: count - 2, through: minRuleRow, by: -1) {
            if isHorizontalRule(rows[r]), isPromptPrefixLine(rows[r + 1]) {
                let nonBlankBelow = ((r + 2)..<count).reduce(0) { acc, idx in
                    acc + (rows[idx].allSatisfy(\.isWhitespace) ? 0 : 1)
                }
                if nonBlankBelow <= 10 {
                    foundRuleRow = r
                    break
                }
            }
        }
        guard let ruleRow = foundRuleRow else { return nil }

        var dockTop = ruleRow
        var hasLiveDock = false

        // Step 1: Scan optional queued-message rows (`▸ ...` + `└ Sending to agent...`) directly above `ruleRow`.
        var cursor = ruleRow - 1
        var queuedCount = 0
        var sawQueuedSubRow = false
        while cursor >= 2, queuedCount < 6 {
            if isQueuedMessageSubRow(rows[cursor]) {
                sawQueuedSubRow = true
                cursor -= 1
                queuedCount += 1
            } else if isQueuedMessageRow(rows[cursor]) {
                cursor -= 1
                queuedCount += 1
            } else {
                break
            }
        }
        if sawQueuedSubRow {
            dockTop = cursor + 1
            hasLiveDock = true
        }

        // Step 2: Scan an optional Braille spinner or `N/M steps` checklist block directly above `cursor`
        // (allowing at most 1 blank separator row between the checklist and queued-message / input rule).
        var scanCursor = cursor
        if scanCursor >= 3, rows[scanCursor].allSatisfy(\.isWhitespace) {
            scanCursor -= 1
        }
        if scanCursor >= 2 {
            if isStepProgressHeaderRow(rows[scanCursor]) {
                dockTop = scanCursor
                hasLiveDock = true
            } else if isChecklistItemRow(rows[scanCursor]) {
                var probe = scanCursor - 1
                var scanned = 1
                while probe >= 2, scanned < 24 {
                    if isStepProgressHeaderRow(rows[probe]) {
                        dockTop = probe
                        hasLiveDock = true
                        break
                    } else if isChecklistItemRow(rows[probe]) || isChecklistContinuationRow(rows[probe]) {
                        probe -= 1
                        scanned += 1
                    } else {
                        break
                    }
                }
            }
        }

        let rowCount = count - dockTop
        guard rowCount >= 2, count - rowCount >= 2 else { return nil }
        return BottomInputDock(ruleRow: ruleRow, rowCount: rowCount, hasLiveDock: hasLiveDock)
    }

    /// Anchors `newBody` directly against already-stored `bodyRows` around `anchor`, returning
    /// the exact `liveWindowStart` index in `bodyRows` when a unique majority of substantive
    /// lines agrees (and beats any runner-up offset by at least 2 votes).
    private static func matchWindowStart(
        newBody: [String],
        in bodyRows: [TerminalStyledRow],
        columns: Int,
        near anchor: Int
    ) -> Int? {
        let bodyLen = newBody.count
        guard bodyLen >= 2, !bodyRows.isEmpty else { return nil }
        let searchStart = max(0, anchor - bodyLen * 2)
        let searchEnd = min(bodyRows.count, anchor + bodyLen * 3)
        guard searchEnd - searchStart >= 2 else { return nil }

        let slicePlain = bodyRows[searchStart..<searchEnd].map { rowMatchKey($0, columns: columns) }
        let existingUnique = uniqueSubstantiveRows(slicePlain)
        let incomingUnique = uniqueSubstantiveRows(newBody)
        guard !existingUnique.isEmpty, !incomingUnique.isEmpty else { return nil }

        var votes: [Int: Int] = [:]
        for (text, incomingIdx) in incomingUnique {
            guard !isTransientScrollIndicator(text),
                  let sliceIdx = existingUnique[text]
            else { continue }
            let candidateStart = (searchStart + sliceIdx) - incomingIdx
            votes[candidateStart, default: 0] += 1
        }
        let ranked = votes.sorted { $0.value != $1.value ? $0.value > $1.value : abs($0.key - anchor) < abs($1.key - anchor) }
        guard let best = ranked.first, best.value >= 2 else { return nil }
        let runnerUp = ranked.dropFirst().first?.value ?? 0
        guard best.value - runnerUp >= 2 else { return nil }
        return best.key
    }

    private static func sliceBody<T>(_ rows: [T], bands: TerminalPinnedBands) -> [T] {
        let start = min(bands.top, rows.count)
        let end = max(start, rows.count - bands.bottom)
        return Array(rows[start..<min(end, rows.count)])
    }

    /// Shift matcher that handles both full-height viewports (`minimumVotes = 2`) and
    /// keyboard-shrunk alt-screen viewports (`<= 6` visible body rows) where only 1 long
    /// unique line may overlap across a 3-row jump.
    static func matchAlternateShift(old: [String], new: [String]) -> RowShiftMatch {
        let bodyCount = min(old.count, new.count)
        guard bodyCount >= 2 else { return .unmatched }
        let maxShift = max(12, bodyCount - 1)
        let standard = RowShiftMatcher(maximumShift: maxShift, minimumVotes: 2).match(old: old, new: new)
        if case .shift = standard { return standard }
        guard bodyCount <= 8 else { return standard }

        // Small-viewport fallback: require 1 unique non-trivial line (>= 6 non-space chars)
        // with zero competing shifts.
        let oldUnique = uniqueSubstantiveRows(old)
        let newUnique = uniqueSubstantiveRows(new)
        var votes: [Int: Int] = [:]
        for (text, oldIdx) in oldUnique {
            guard let newIdx = newUnique[text] else { continue }
            votes[newIdx - oldIdx, default: 0] += 1
        }
        guard votes.count == 1, let only = votes.first, abs(only.key) <= maxShift else {
            return standard
        }
        return .shift(only.key)
    }

    private static func uniqueSubstantiveRows(_ rows: [String]) -> [String: Int] {
        var seen: [String: Int] = [:]
        var repeated: Set<String> = []
        for (index, raw) in rows.enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 6 else { continue }
            if seen[raw] != nil {
                repeated.insert(raw)
            } else {
                seen[raw] = index
            }
        }
        return seen.filter { !repeated.contains($0.key) }
    }

    private static func buildRows(
        from spans: [CmuxGrid.Span],
        count: Int,
        columns: Int,
        spansSortedByColumn: Bool = false
    ) -> [TerminalStyledRow] {
        buildRows(
            from: spans,
            rowRange: 0..<max(0, count),
            columns: columns,
            spansSortedByColumn: spansSortedByColumn)
    }

    private static func buildRows(
        from spans: [CmuxGrid.Span],
        rowRange: Range<Int>,
        columns: Int,
        spansSortedByColumn: Bool = false
    ) -> [TerminalStyledRow] {
        let count = rowRange.count
        guard count > 0, columns > 0 else { return [] }
        let lower = rowRange.lowerBound
        let upper = rowRange.upperBound
        var buckets = [[TerminalStyledRun]](repeating: [], count: count)
        spans.withUnsafeBufferPointer { buf in
            for idx in 0..<buf.count {
                let row = buf[idx].row
                guard row >= lower, row < upper else { continue }
                let col = buf[idx].column
                guard col >= 0, col < columns else { continue }
                let spanText = buf[idx].text
                guard !spanText.isEmpty else { continue }
                let isPrintableASCII = spanText.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
                let width: Int
                if let explicit = buf[idx].cellWidth {
                    width = explicit
                } else if isPrintableASCII {
                    width = spanText.utf8.count
                } else {
                    width = spanText.reduce(0) { $0 + CmuxCellWidth.of($1) }
                }
                guard width > 0, width <= columns - col else { continue }
                var text = spanText
                if text.utf8.count > width, isPrintableASCII {
                    text = String(text.prefix(width))
                }
                buckets[row - lower].append(
                    TerminalStyledRun(column: col, width: width, text: text, style: buf[idx].style))
            }
        }
        return buckets.map { runs in
            let sorted = (!spansSortedByColumn && runs.count > 1)
                ? runs.sorted { $0.column < $1.column }
                : runs
            return TerminalStyledRow(runs: sorted)
        }
    }

    private static func clip(_ row: TerminalStyledRow, to columns: Int) -> TerminalStyledRow {
        guard row.runs.contains(where: { $0.column + $0.width > columns }) else { return row }
        var kept: [TerminalStyledRun] = []
        kept.reserveCapacity(row.runs.count)
        for run in row.runs where run.column < columns {
            if run.column + run.width <= columns {
                kept.append(run)
                continue
            }
            // Fast path for printable ASCII where byte count == cell width.
            if run.text.utf8.count == run.width, run.text.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) {
                let take = columns - run.column
                if take > 0 {
                    kept.append(TerminalStyledRun(
                        column: run.column, width: take, text: String(run.text.prefix(take)), style: run.style))
                }
                continue
            }
            var totalWidth = 0
            var edge = run.column
            var cutIndex = run.text.startIndex
            var hitEdge = false
            var idx = run.text.startIndex
            let end = run.text.endIndex
            while idx < end {
                let w = CmuxCellWidth.of(run.text[idx])
                totalWidth += w
                if !hitEdge {
                    if edge + w <= columns {
                        edge += w
                        cutIndex = run.text.index(after: idx)
                    } else {
                        hitEdge = true
                    }
                }
                idx = run.text.index(after: idx)
            }
            guard totalWidth == run.width else { continue }
            if cutIndex > run.text.startIndex {
                kept.append(TerminalStyledRun(
                    column: run.column, width: edge - run.column, text: String(run.text[..<cutIndex]), style: run.style))
            }
        }
        return TerminalStyledRow(runs: kept)
    }
}
