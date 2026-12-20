import Foundation

/// Turns the `render_grid` frames cmux replays into VT bytes for the app's
/// terminal. The first grid, and any grid the terminal cannot be patched to,
/// is a full paint: a reset, the theme, scrollback, every row, the modes and
/// the cursor. Every later grid is a patch of the rows, modes, cursor and
/// colors that differ from the one painted before, and scrollback the Mac
/// gained is pushed into the terminal's history line by line, so history is
/// never painted twice. A primary screen whose rows change over the same
/// scrollback is patched too, so a reader keeps their place in it.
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
    private var installedOpeningHistory: CmuxGrid.OpeningHistory?

    init(applyTheme: Bool = true) {
        self.applyTheme = applyTheme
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

    /// The first grid row a terminal of `localRows` shows: the bottom rows,
    /// moved up when the cursor sits above them.
    static func firstRow(gridRows: Int, localRows: Int, cursorRow: Int?) -> Int {
        guard localRows < gridRows else { return 0 }
        let bottom = gridRows - localRows
        guard let cursorRow else { return bottom }
        return min(bottom, max(0, cursorRow))
    }

    /// What the phone should be displaying, including horizontal clipping and blank padding.
    /// Ghostty can trim or pad trailing spaces when it reads a row back.
    func matchesViewport(_ viewport: [String]) -> Bool {
        guard let painted, viewport.count == painted.lines.count else { return false }
        for (line, visible) in zip(painted.lines, viewport) {
            var expected = ""
            var edge = 0
            for run in line {
                guard run.column >= edge else { return false }
                expected += String(repeating: " ", count: run.column - edge) + run.text
                edge = run.column + run.width
            }
            guard expected.dropLast(expected.reversed().prefix(while: { $0 == " " }).count)
                    == visible.dropLast(visible.reversed().prefix(while: { $0 == " " }).count) else { return false }
        }
        return true
    }

    /// The terminal no longer shows what was painted (a new terminal, or a
    /// reconnect): the next grid is a full paint.
    mutating func forget() {
        painted = nil
        installedOpeningHistory = nil
    }

    /// Paints `grid` for a terminal of `local` cells, or of the grid's own size
    /// when `local` is nil. A smaller terminal shows the grid clipped, never
    /// wrapped or scaled: columns past its width are cut at the right (a wide
    /// cell that would straddle the edge is dropped), and the rows kept are the
    /// bottom ones, moved up only as far as the cursor needs. Rows above them
    /// are not pushed into history. A larger terminal shows the grid at its top
    /// left and leaves the rest blank.
    @discardableResult
    mutating func encode(_ grid: CmuxGrid?, local: CmuxGrid.Size? = nil) -> Paint {
        guard var grid, grid.isFull, grid.isPaintable else { return Paint(bytes: Data(), kind: .skipped) }
        let size = local ?? CmuxGrid.Size(columns: grid.columns, rows: grid.rows)
        guard size.isWithinLimits else { return Paint(bytes: Data(), kind: .skipped) }
        if grid.scrollbackRows > 0, let seed = grid.openingHistory, installedOpeningHistory !== seed {
            grid = grid.includingOpeningHistory(seed)
            installedOpeningHistory = seed
        } else if grid.openingHistory == nil {
            installedOpeningHistory = nil
        }
        var last = painted
        painted = nil
        var next = Painted(grid, size: size, previous: &last, theme: applyTheme ? grid.theme : nil)
        // Only a terminal the caller sizes resizes itself before it is painted.
        if local != nil, last?.takesRowChange(to: next) == true { last?.followTerminalResize(to: next.rows) }
        defer { painted = next }
        guard let previous = last, let patchPushed = previous.patchLinesPushed(to: next) else {
            let freshPushed = next.screen == .alternate ? 0 : next.historyCount
            return Paint(bytes: bytes(Painted.blank(like: next), next, fresh: true, pushed: freshPushed), kind: .full)
        }
        next.carry(from: previous, pushed: patchPushed)
        let patch = bytes(previous, next, fresh: false, pushed: patchPushed)
        return Paint(bytes: patch, kind: patch.isEmpty ? .unchanged : .diff)
    }

    private func bytes(_ old: Painted, _ new: Painted, fresh: Bool, pushed: Int) -> Data {
        var plan = Plan(old: old, new: new, fresh: fresh, pushed: pushed)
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
        var historyStorage: [Line]
        var historyHead = 0
        var sourceColumns: Int
        var historySpans: [CmuxGrid.Span]
        var historyScrollbackID: UInt64 = 0
        var reusedHistory = false
        /// Non-nil when `init` already proved `next.history` is `previous.history`
        /// grown by exactly this many pushed rows (same rowSpace and verified span prefix).
        var reusedHistoryPushed: Int?
        var maxScrollbackRows: Int?

        var history: ArraySlice<Line> { historyStorage[historyHead...] }
        var historyCount: Int { historyStorage.count - historyHead }
        var modes: [ModeKey: Bool]
        var cursor: CmuxGrid.Cursor?
        var theme: CmuxGrid.Theme?
        var historyTotal: UInt64?
        var rowSpace: UInt64?
        /// The pane's own rows, which a smaller terminal shows only some of.
        var paneRows: Int
        /// Rows the terminal moved to its scrollback as it shrank, which the
        /// pane has not yet moved to its own.
        var held: [Line] = []
        /// The terminal changed rows and the pane may yet follow.
        var awaitsPane = false
        /// The newest scrollback lines the terminal took back onto its screen
        /// and the pane has not.
        var pulled = 0
        /// How many of those this paint pushes into scrollback again.
        var restored = 0

        /// Rows nothing is known about, so each is erased and painted.
        private static let unknown: Line = [Run(column: -1, width: 0, text: "", style: .default)]

        init(_ grid: CmuxGrid, size: CmuxGrid.Size, previous: inout Painted?, theme: CmuxGrid.Theme?) {
            maxScrollbackRows = grid.maxScrollbackRows
            historyTotal = grid.historyRows
            rowSpace = grid.rowSpaceRevision
            paneRows = grid.rows
            surfaceID = grid.surfaceID
            epoch = grid.renderEpoch
            columns = size.columns
            rows = size.rows
            screen = grid.activeScreen
            let top = CmuxGridEncoder.firstRow(
                gridRows: grid.rows, localRows: size.rows, cursorRow: grid.cursor?.row)
            let screenLines = Self.lines(grid.rowSpans, count: grid.rows, columns: grid.columns)
            lines = (top..<min(grid.rows, top + size.rows)).map { Self.clip(screenLines[$0], to: size.columns) }
                + Array(repeating: [], count: max(0, size.rows - grid.rows))
            sourceColumns = grid.columns
            historySpans = grid.scrollbackSpans
            historyScrollbackID = grid.scrollbackProvenance.id
            // The wire flag is relative to the decoded predecessor. A slow viewer
            // may have skipped it, so verify both grids share the same retained spans.
            if grid.scrollbackUnchanged, let prev = previous,
               prev.surfaceID == grid.surfaceID, prev.epoch == grid.renderEpoch,
               prev.sourceColumns == grid.columns, prev.columns == size.columns,
               prev.historyCount == grid.scrollbackRows, prev.historyTotal == grid.historyRows,
               prev.rowSpace == grid.rowSpaceRevision,
               (grid.scrollbackProvenance.id == prev.historyScrollbackID
                || grid.scrollbackSpans.withUnsafeBufferPointer({ current in
                    prev.historySpans.withUnsafeBufferPointer { $0.baseAddress == current.baseAddress && $0.count == current.count }
                })) {
                historyStorage = prev.historyStorage
                historyHead = prev.historyHead
                reusedHistory = true
                reusedHistoryPushed = 0
            } else if var prev = previous,
                      prev.surfaceID == grid.surfaceID, prev.epoch == grid.renderEpoch,
                      prev.sourceColumns == grid.columns, prev.columns == size.columns,
                      prev.rows == size.rows, prev.screen == grid.activeScreen,
                      prev.rowSpace != nil, prev.rowSpace == grid.rowSpaceRevision,
                      let prevTotal = prev.historyTotal, let nextTotal = grid.historyRows,
                      nextTotal >= prevTotal
            {
                let pushed = Int(clamping: nextTotal - prevTotal)
                let kept = grid.scrollbackRows - pushed
                let prevCount = prev.historyCount
                let dropped = prevCount - kept
                let provenanceMatches =
                    grid.scrollbackProvenance.parentID != 0
                    && grid.scrollbackProvenance.parentID == prev.historyScrollbackID
                    && grid.scrollbackProvenance.parentRows == prevCount
                    && grid.scrollbackProvenance.dropped == dropped
                    && grid.scrollbackProvenance.kept == kept
                if kept > 0, dropped >= 0, (pushed > 0 || dropped == 0),
                   (prev.screen == .primary || (pushed == 0 && dropped == 0)),
                   provenanceMatches || Self.spanShiftMatches(
                       previous: prev.historySpans, previousRowCount: prevCount,
                       current: grid.scrollbackSpans, dropped: dropped, kept: kept)
                {
                    // Steal `prev.historyStorage` with unique ownership (zero copy of kept rows).
                    previous = nil
                    var reused = prev.historyStorage
                    var head = prev.historyHead + dropped
                    prev.historyStorage = []
                    prev.historyHead = 0
                    previous = prev
                    if pushed > 0 {
                        let added = Self.lines(
                            grid.scrollbackSpans,
                            rowRange: kept..<grid.scrollbackRows,
                            columns: grid.columns,
                            sortedByRow: grid.scrollbackProvenance.isSortedInBounds
                        ).map { Self.clip($0, to: size.columns) }
                        reused.append(contentsOf: added)
                    }
                    if head >= 512, head * 2 >= reused.count {
                        reused.removeFirst(head)
                        head = 0
                    }
                    historyStorage = reused
                    historyHead = head
                    reusedHistory = (pushed == 0 && dropped == 0)
                    reusedHistoryPushed = pushed
                } else {
                    historyStorage = Self.lines(grid.scrollbackSpans, count: grid.scrollbackRows, columns: grid.columns)
                        .map { Self.clip($0, to: size.columns) }
                    historyHead = 0
                }
            } else {
                historyStorage = Self.lines(grid.scrollbackSpans, count: grid.scrollbackRows, columns: grid.columns)
                    .map { Self.clip($0, to: size.columns) }
                historyHead = 0
            }
            modes = Dictionary(
                grid.modes.filter { (0...65_535).contains($0.code) }.map { (ModeKey(code: $0.code, ansi: $0.ansi), $0.on) },
                uniquingKeysWith: { _, last in last })
            cursor = grid.cursor.map {
                CmuxGrid.Cursor(
                    row: $0.row - top, column: $0.column, visible: $0.visible, shape: $0.shape,
                    blinking: $0.blinking)
            }
            self.theme = theme
        }

        /// A line cut to `columns`: runs past the edge are dropped or cut
        /// between grapheme clusters, so a wide cell is never split.
        private static func clip(_ line: Line, to columns: Int) -> Line {
            guard line.contains(where: { $0.column + $0.width > columns }) else { return line }
            var kept: Line = []
            for run in line where run.column < columns {
                if run.column + run.width <= columns {
                    kept.append(run)
                    continue
                }
                let availableWidth = columns - run.column
                var edge = run.column
                var text = ""
                if run.text.reduce(0, { $0 + CmuxCellWidth.of($1) }) == run.width {
                    for cluster in run.text {
                        let width = CmuxCellWidth.of(cluster)
                        guard edge + width <= columns else { break }
                        text.append(cluster)
                        edge += width
                    }
                } else {
                    for cluster in run.text.prefix(availableWidth) {
                        text.append(cluster)
                        edge += 1
                    }
                }
                if !text.isEmpty {
                    kept.append(Run(column: run.column, width: edge - run.column, text: text, style: run.style))
                }
            }
            return kept
        }

        private init(like other: Painted) {
            surfaceID = other.surfaceID
            epoch = other.epoch
            columns = other.columns
            rows = other.rows
            screen = .primary
            lines = Array(repeating: [], count: other.rows)
            sourceColumns = other.sourceColumns
            historySpans = []
            historyStorage = []
            historyHead = 0
            modes = [:]
            paneRows = other.paneRows
        }

        /// The terminal right after a reset, as `like` is sized.
        static func blank(like other: Painted) -> Painted {
            Painted(like: other)
        }

        private static func spanShiftMatches(
            previous: [CmuxGrid.Span],
            previousRowCount: Int,
            current: [CmuxGrid.Span],
            dropped: Int,
            kept: Int
        ) -> Bool {
            guard dropped >= 0, kept >= 0, dropped + kept == previousRowCount else { return false }
            return previous.withUnsafeBufferPointer { pBuf in
                current.withUnsafeBufferPointer { cBuf in
                    var pi = 0
                    let pCount = pBuf.count
                    var lastPRow = -1
                    while pi < pCount {
                        let pRow = pBuf[pi].row
                        if pRow < lastPRow { return false }
                        lastPRow = pRow
                        if pRow >= dropped { break }
                        pi += 1
                    }

                    var ci = 0
                    let cCount = cBuf.count
                    var lastCRow = -1
                    while ci < cCount {
                        let cRow = cBuf[ci].row
                        if cRow < lastCRow { return false }
                        lastCRow = cRow
                        if cRow >= kept { break }
                        guard pi < pCount else { return false }
                        let pRow = pBuf[pi].row
                        guard pRow < previousRowCount,
                              cRow == pRow - dropped,
                              cBuf[ci].column == pBuf[pi].column,
                              cBuf[ci].cellWidth == pBuf[pi].cellWidth,
                              cBuf[ci].style == pBuf[pi].style,
                              cBuf[ci].text == pBuf[pi].text
                        else { return false }
                        pi += 1
                        ci += 1
                    }
                    while pi < pCount {
                        if pBuf[pi].row < previousRowCount { return false }
                        pi += 1
                    }
                    while ci < cCount {
                        if cBuf[ci].row < kept { return false }
                        ci += 1
                    }
                    return true
                }
            }
        }

        private static func lines(_ spans: [CmuxGrid.Span], count: Int, columns: Int) -> [Line] {
            lines(spans, rowRange: 0..<max(0, count), columns: columns)
        }

        private static func lines(
            _ spans: [CmuxGrid.Span],
            rowRange: Range<Int>,
            columns: Int,
            sortedByRow: Bool = false
        ) -> [Line] {
            let count = rowRange.count
            guard count > 0, columns > 0 else { return [] }
            let lower = rowRange.lowerBound
            let upper = rowRange.upperBound
            var lines = [Line](repeating: [], count: count)
            spans.withUnsafeBufferPointer { buf in
                var startIdx = 0
                if sortedByRow && lower > 0 {
                    var lo = 0
                    var hi = buf.count
                    while lo < hi {
                        let mid = lo &+ ((hi &- lo) &>> 1)
                        if buf[mid].row < lower {
                            lo = mid &+ 1
                        } else {
                            hi = mid
                        }
                    }
                    startIdx = lo
                }
                for idx in startIdx..<buf.count {
                    let row = buf[idx].row
                    if row < lower { continue }
                    if row >= upper {
                        if sortedByRow { break }
                        continue
                    }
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
                    if isPrintableASCII {
                        if text.utf8.count > width {
                            text = String(text.prefix(width))
                        }
                    } else {
                        text = CmuxGridEncoder.strippingKittyPlaceholders(text, width: width)
                    }
                    lines[row - lower].append(Run(column: col, width: width, text: text, style: buf[idx].style))
                }
            }
            for index in lines.indices where lines[index].count > 1 {
                lines[index].sort { $0.column < $1.column }
            }
            return lines
        }

        var autowrap: Bool { modes[ModeKey(code: 7, ansi: false)] ?? true }
        var originMode: Bool { modes[ModeKey(code: 6, ansi: false)] ?? false }

        /// A terminal that shrinks while still owed lines would put them out of
        /// order, so it is painted again.
        func takesRowChange(to next: Painted) -> Bool {
            surfaceID == next.surfaceID && epoch == next.epoch && columns == next.columns && rows != next.rows
                && screen == .primary && next.screen == .primary && (next.rows > rows || pulled == 0)
        }

        /// As the terminal resizes itself: blank rows under the cursor go first
        /// and then its top rows move to scrollback, and it takes scrollback
        /// back only with the cursor on its last row.
        mutating func followTerminalResize(to target: Int) {
            if target < rows {
                let cursorRow = cursor?.row ?? rows - 1
                let blank = lines.indices.reversed().prefix { $0 > cursorRow && lines[$0].isEmpty }.count
                held += lines.prefix(max(0, rows - target - blank))
            } else if cursor?.row == rows - 1 {
                let moved = min(target - rows, held.count)
                held.removeLast(moved)
                pulled = min(history.count, pulled + target - rows - moved)
            }
            rows = target
            lines = Array(repeating: Self.unknown, count: target)
            cursor = nil
            awaitsPane = true
        }

        /// What of `previous` still holds once this is painted over it.
        mutating func carry(from previous: Painted, pushed: Int) {
            restore(from: previous, after: pushed)
            // A pane that has followed holds everything the terminal moved.
            guard !(previous.awaitsPane && paneRows != previous.paneRows) else { return }
            held = Array(previous.held.dropFirst(previous.alreadyHeld(pushed, of: self)))
            awaitsPane = previous.awaitsPane
        }

        /// Lines the terminal pulled up go back where the pane will not take them:
        /// at once where it is as tall as the terminal, and ahead of any new
        /// line. Until then a shorter pane may still grow and keep them.
        private mutating func restore(from previous: Painted, after pushed: Int) {
            var owed = previous.pulled
            if previous.awaitsPane, paneRows > previous.paneRows,
               let before = previous.historyTotal, let after = historyTotal, after < before {
                owed = max(0, owed - Int(clamping: before - after))
            }
            guard rows <= paneRows || pushed > 0 else {
                pulled = owed
                return
            }
            restored = max(0, min(owed, historyCount - pushed))
        }

        /// How many of the `pushed` lines at the end of `next`'s scrollback the
        /// terminal moved to its own already.
        func alreadyHeld(_ pushed: Int, of next: Painted) -> Int {
            zip(next.history.suffix(pushed), held).prefix { pair in pair.0 == pair.1 }.count
        }

        /// Returns the number of scrollback lines pushed if `self` can patch to `next`,
        /// or `nil` when a full paint is required.
        func patchLinesPushed(to next: Painted) -> Int? {
            guard surfaceID == next.surfaceID, epoch == next.epoch, columns == next.columns, rows == next.rows,
                screen == next.screen
            else { return nil }
            if screen == .alternate {
                if next.reusedHistory || next.reusedHistoryPushed == 0 || shorterReplay(of: next) || history == next.history {
                    return 0
                }
                return nil
            }
            return linesPushed(to: next)
        }

        /// How many lines `next` gained at its end over this history, or nil
        /// when it is not this grown. The producer's own count of lines pushed
        /// decides when it can: repeated or blank lines look the same before
        /// and after. Without it, or when the producer's rows moved, the lines
        /// are matched by content, and the Mac's dropped head is allowed for.
        func linesPushed(to next: Painted) -> Int? {
            if let fastPushed = next.reusedHistoryPushed { return fastPushed }
            if history.isEmpty { return next.historyCount }
            if next.reusedHistory || shorterReplay(of: next) { return 0 }
            if awaitsPane, next.paneRows > paneRows, gaveBack(to: next) { return 0 }
            guard let before = historyTotal, let after = next.historyTotal else {
                return Self.matched(from: history, to: next.history)
            }
            return counted(from: before, to: after, next)
        }

        // A poll after the deep opening replay may return a shorter window
        // onto the same history. A clear or rewrite must still reset Ghostty.
        private func shorterReplay(of next: Painted) -> Bool {
            guard let before = maxScrollbackRows, let after = next.maxScrollbackRows,
                  after > 0, after < before, next.history.count == after, history.count > after,
                  historyTotal == next.historyTotal, rowSpace == next.rowSpace else { return false }
            return history.suffix(after).elementsEqual(next.history)
        }

        /// With the producer's counts, anything but plain growth (its rows
        /// moved, its count went back, history changed with nothing pushed) is
        /// a history that was cleared or rewritten, so it is painted again.
        private func counted(from before: UInt64, to after: UInt64, _ next: Painted) -> Int? {
            guard rowSpace == next.rowSpace, after >= before else { return nil }
            let pushed = Int(clamping: after - before)
            guard pushed > 0 else { return history == next.history ? 0 : nil }
            let kept = next.history.count - pushed
            guard kept > 0 else { return next.history.count }
            guard history.count >= kept, history.suffix(kept) == next.history.prefix(kept) else { return nil }
            return pushed
        }

        /// A taller pane takes its newest scrollback back onto its screen. It
        /// is a patch only while the terminal's scrollback lacks those lines
        /// too; once it has them, nothing but a reset removes them.
        private func gaveBack(to next: Painted) -> Bool {
            guard let before = historyTotal, let after = next.historyTotal, after <= before else { return false }
            let back = Int(clamping: before - after)
            guard back <= next.paneRows - paneRows, back <= pulled else { return false }
            let kept = history.dropLast(back)
            let shared = min(kept.count, next.history.count)
            return kept.suffix(shared) == next.history.suffix(shared) && (shared > 0 || next.history.isEmpty)
        }

        static func matched(from old: ArraySlice<Line>, to new: ArraySlice<Line>) -> Int? {
            if old.isEmpty { return new.count }
            guard new.count >= old.count, let first = new.first else { return nil }
            for dropped in 0..<old.count {
                let oldIdx = old.index(old.startIndex, offsetBy: dropped)
                if old[oldIdx] == first {
                    let overlap = old.count - dropped
                    let newEnd = new.index(new.startIndex, offsetBy: overlap)
                    if overlap <= new.count, old[oldIdx...].elementsEqual(new[..<newEnd]) { return new.count - overlap }
                }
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
        let pushed: Int
        private var shadow: [Line]
        private var began = false

        init(old: Painted, new: Painted, fresh: Bool, pushed: Int) {
            self.old = old
            self.new = new
            self.fresh = fresh
            self.pushed = pushed
            shadow = old.lines
        }

        mutating func run() {
            if fresh { writer.raw("\u{1B}c") }
            sendTheme()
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
            // Nothing is held while lines are owed: a grow takes held ones first.
            let owed = new.history.suffix(pushed + new.restored)
            var lines = Array(owed.dropFirst(old.alreadyHeld(pushed, of: new)))
            if fresh, new.screen == .alternate { lines = Array(new.history) }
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
                    writer.attach(text)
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

        /// Mouse modes that select one setting between them. Ghostty keeps one
        /// event selector (9, 1000, 1002, 1003) and one format (1005, 1006,
        /// 1015, 1016), and resetting any member clears it, so a group is sent
        /// as its resets first and its active member last.
        private static let exclusiveGroups: [[Int]] = [[9, 1000, 1002, 1003], [1005, 1006, 1015, 1016]]

        private static let grouped: Set<Int> = Set(exclusiveGroups.joined())

        /// Modes a terminal has on after a reset. A frame that stops listing a
        /// mode means it is back at this.
        private static func isOnByDefault(_ key: ModeKey) -> Bool {
            key.ansi ? key.code == 12 : [7, 1007, 1035, 1036, 2027].contains(key.code)
        }

        private func value(_ modes: [ModeKey: Bool], _ key: ModeKey) -> Bool {
            modes[key] ?? Self.isOnByDefault(key)
        }

        private mutating func sendModes(early: Bool) {
            let listed = fresh ? Set(new.modes.keys) : Set(old.modes.keys).union(new.modes.keys)
            let keys = listed.sorted { ($0.ansi ? 0 : 1, $0.code) < ($1.ansi ? 0 : 1, $1.code) }
            for key in keys where Self.isEarly(key) == early && Self.isPlain(key) {
                let now = value(new.modes, key)
                guard fresh || value(old.modes, key) != now else { continue }
                writer.privateMode(key.code, ansi: key.ansi, on: now)
            }
            guard !early else { return }
            for group in Self.exclusiveGroups { sendGroup(group) }
        }

        private static func isPlain(_ key: ModeKey) -> Bool {
            key.ansi || !(handledApart.contains(key.code) || grouped.contains(key.code))
        }

        /// Resets first, the active member last. A reset clears the group's
        /// selector, so a group that changed is sent whole, members the frame
        /// no longer lists included.
        private mutating func sendGroup(_ group: [Int]) {
            let keys = group.map { ModeKey(code: $0, ansi: false) }
            let changed = fresh
                ? keys.contains { new.modes[$0] != nil }
                : keys.contains { value(old.modes, $0) != value(new.modes, $0) }
            guard changed else { return }
            for key in keys where !value(new.modes, key) && (!fresh || new.modes[key] != nil) {
                writer.privateMode(key.code, ansi: false, on: false)
            }
            for key in keys where value(new.modes, key) { writer.privateMode(key.code, ansi: false, on: true) }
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
            let before = fresh ? nil : old.theme
            guard let theme = new.theme else {
                if before != nil { writer.resetDynamicColors() }
                return
            }
            let colors: [(set: Int, reset: Int, now: CmuxGrid.RGB?, was: CmuxGrid.RGB?)] = [
                (10, 110, theme.foreground, before?.foreground), (11, 111, theme.background, before?.background),
                (12, 112, theme.cursor, before?.cursor),
            ]
            for color in colors where color.now != color.was {
                if let now = color.now { writer.dynamicColor(color.set, now) } else { writer.resetDynamicColor(color.reset) }
            }
            sendPalette(theme.palette, before: before?.palette)
        }

        /// Entries that differ from the last paint. With no last paint the
        /// terminal is at its own colors: the first 16 are sent, and the rest
        /// only where they are not the xterm cube and ramp.
        private mutating func sendPalette(_ palette: [CmuxGrid.RGB], before: [CmuxGrid.RGB]?) {
            var entries: [(index: Int, color: CmuxGrid.RGB)] = []
            for (index, color) in palette.enumerated() {
                if let before, before.indices.contains(index) {
                    if before[index] != color { entries.append((index, color)) }
                } else if index < 16 || color != CmuxGridEncoder.standardPaletteColor(index) {
                    entries.append((index, color))
                }
            }
            writer.palette(entries)
            if let before, before.count > palette.count {
                writer.resetPalette(Array(palette.count..<before.count))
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
