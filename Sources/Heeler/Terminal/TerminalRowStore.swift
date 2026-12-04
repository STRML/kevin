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
    private(set) var theme: CmuxGrid.Theme?

    /// Ordered scrollable body rows (oldest at index 0, newest at `count - 1`).
    private(set) var bodyRows: [TerminalStyledRow] = []
    private(set) var pinnedTopRows: [TerminalStyledRow] = []
    private(set) var pinnedBottomRows: [TerminalStyledRow] = []

    /// Where the live viewport's body starts inside `bodyRows`.
    /// In `.primary` mode, always `max(0, bodyRows.count - viewportRows)`.
    /// In `.alternate` mode, moves up/down as the remote TUI scrolls inside the stitched canvas.
    private(set) var liveWindowStart = 0

    // Primary-screen incremental merge state.
    private var rowSpaceRevision: UInt64?
    private var historyTotal: UInt64?

    // Alternate-screen frame stitching state.
    private var lastLiveRows: [TerminalStyledRow] = []
    private var activeBands = TerminalPinnedBands()

    init(maxRows: Int = defaultMaxRows) {
        self.maxRows = max(64, maxRows)
    }

    var isEmpty: Bool { bodyRows.isEmpty }

    var visibleBodyRowCount: Int {
        max(1, viewportRows - pinnedTopRows.count - pinnedBottomRows.count)
    }

    /// How many rows below the remote TUI's current viewport exist in `bodyRows`.
    /// Zero when the remote TUI is at the newest edge of the canvas.
    var distanceFromLiveBottom: Int {
        guard mode == .alternate else { return 0 }
        let bottomStart = max(0, bodyRows.count - visibleBodyRowCount)
        return max(0, bottomStart - liveWindowStart)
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
        rowSpaceRevision = nil
        historyTotal = nil
        lastLiveRows = []
        activeBands = TerminalPinnedBands()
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
        let top = CmuxGridEncoder.firstRow(
            gridRows: grid.rows, localRows: targetRows, cursorRow: grid.cursor?.row)

        let rawLive = Self.buildRows(from: grid.rowSpans, count: grid.rows, columns: grid.columns)
        let clippedLive: [TerminalStyledRow] = (top..<min(grid.rows, top + targetRows)).map {
            Self.clip(rawLive[$0], to: targetCols)
        } + Array(repeating: .empty, count: max(0, targetRows - grid.rows))

        let geometryChanged = surfaceID != grid.surfaceID
            || renderEpoch != grid.renderEpoch
            || columns != targetCols
            || viewportRows != targetRows
            || mode != targetMode

        theme = grid.theme ?? theme

        if targetMode == .primary {
            let rawScrollback = Self.buildRows(
                from: grid.scrollbackSpans, count: grid.scrollbackRows, columns: grid.columns)
            let clippedScrollback = rawScrollback.map { Self.clip($0, to: targetCols) }
            return ingestPrimary(
                grid: grid,
                cols: targetCols,
                rows: targetRows,
                scrollback: clippedScrollback,
                live: clippedLive,
                geometryChanged: geometryChanged)
        } else {
            return ingestAlternate(
                grid: grid,
                cols: targetCols,
                rows: targetRows,
                live: clippedLive,
                geometryChanged: geometryChanged,
                preserveHistoryOnUnmatched: preserveHistoryOnUnmatched)
        }
    }

    // MARK: - Primary Screen (Real Scrollback)

    private mutating func ingestPrimary(
        grid: CmuxGrid,
        cols: Int,
        rows: Int,
        scrollback: [TerminalStyledRow],
        live: [TerminalStyledRow],
        geometryChanged: Bool
    ) -> TerminalRowStoreUpdate {
        let canIncrement = !geometryChanged
            && !bodyRows.isEmpty
            && rowSpaceRevision != nil
            && rowSpaceRevision == grid.rowSpaceRevision
            && historyTotal != nil
            && grid.historyRows != nil
            && grid.historyRows! >= historyTotal!

        if canIncrement, let prevTotal = historyTotal, let nextTotal = grid.historyRows {
            let delta = Int(clamping: nextTotal - prevTotal)
            if delta <= scrollback.count {
                var update = TerminalRowStoreUpdate()
                let storedHistoryCount = max(0, bodyRows.count - viewportRows)
                var nextBody = Array(bodyRows.prefix(storedHistoryCount))
                if delta > 0 {
                    let newlyPushed = scrollback.suffix(delta)
                    nextBody.append(contentsOf: newlyPushed)
                    update.appendedBottomRows = delta
                }
                let liveStartBeforeTrim = nextBody.count
                nextBody.append(contentsOf: live)

                if nextBody.count > maxRows {
                    let excess = nextBody.count - maxRows
                    nextBody.removeFirst(excess)
                    update.trimmedTopRows = excess
                }

                let dirtyStart = max(0, liveStartBeforeTrim - update.trimmedTopRows - delta)
                if nextBody != bodyRows {
                    update.dirtyRowRange = dirtyStart..<nextBody.count
                }
                bodyRows = nextBody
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
        var combined = scrollback + live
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
        bodyRows = combined
        liveWindowStart = max(0, bodyRows.count - rows)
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
        geometryChanged: Bool,
        preserveHistoryOnUnmatched: Bool
    ) -> TerminalRowStoreUpdate {
        if geometryChanged || bodyRows.isEmpty || lastLiveRows.count != live.count {
            return resetAlternate(grid: grid, cols: cols, rows: rows, live: live)
        }

        let oldPlain = lastLiveRows.map(\.plainText)
        let newPlain = live.map(\.plainText)
        if oldPlain == newPlain {
            // Only styles/cursor changed: patch in place without moving the canvas.
            return patchAlternateInPlace(live: live)
        }

        let effectiveBands: TerminalPinnedBands
        if !activeBands.isEmpty, activeBands.top + activeBands.bottom <= live.count - 2 {
            // Once pinned header/footer chrome is locked for this alternate-screen session,
            // keep it stable so a ticking status bar or coincidentally identical content
            // rows at the viewport edge can never shrink/grow bands and delete/shift body rows.
            effectiveBands = activeBands
        } else {
            effectiveBands = TerminalPinnedBands.between(old: oldPlain, new: newPlain)
        }

        let oldBody = Self.sliceBody(oldPlain, bands: effectiveBands)
        let newBody = Self.sliceBody(newPlain, bands: effectiveBands)
        let match = Self.matchAlternateShift(old: oldBody, new: newBody)

        switch match {
        case .shift(let shift) where shift != 0:
            return applyAlternateShift(
                shift: shift,
                bands: effectiveBands,
                live: live)
        case .shift:
            return patchAlternateInPlace(live: live)
        case .ambiguous, .unmatched:
            // Before treating the frame as unmatched, try anchoring `newBody` directly against
            // the already-stitched `bodyRows` around `liveWindowStart` (recovers cleanly from
            // a skipped intermediate frame or a jump back into previously cached history).
            if !activeBands.isEmpty,
               let anchoredStart = Self.matchWindowStart(
                   newBody: newBody,
                   in: bodyRows,
                   near: liveWindowStart)
            {
                let shift = liveWindowStart - anchoredStart
                if shift != 0 {
                    return applyAlternateShift(
                        shift: shift,
                        bands: effectiveBands,
                        live: live)
                }
                return patchAlternateInPlace(live: live)
            }
            if preserveHistoryOnUnmatched && bodyRows.count > visibleBodyRowCount {
                // Keep the user's scrolled history canvas AND `lastLiveRows` anchor intact
                // (never move `lastLiveRows` without moving `liveWindowStart`, or the next
                // frame would stitch onto the wrong offset and overwrite/drop rows).
                var update = TerminalRowStoreUpdate()
                let nextTop = Array(live.prefix(activeBands.top))
                let nextBottom = activeBands.bottom > 0 ? Array(live.suffix(activeBands.bottom)) : []
                if nextTop != pinnedTopRows || nextBottom != pinnedBottomRows {
                    pinnedTopRows = nextTop
                    pinnedBottomRows = nextBottom
                    update.pinnedBandsChanged = true
                }
                return update
            }
            return resetAlternate(grid: grid, cols: cols, rows: rows, live: live)
        }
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
        bodyRows = live
        liveWindowStart = 0
        lastLiveRows = live
        return TerminalRowStoreUpdate(
            dirtyRowRange: 0..<bodyRows.count,
            pinnedBandsChanged: hadPinned,
            reset: true)
    }

    private mutating func patchAlternateInPlace(live: [TerminalStyledRow]) -> TerminalRowStoreUpdate {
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
        let isScrolledBack = distanceFromLiveBottom > 0
        var firstDirty: Int?
        var lastDirty: Int?
        for offset in 0..<max(0, end - liveWindowStart) {
            let idx = liveWindowStart + offset
            let incoming = body[offset]
            let existing = bodyRows[idx]
            guard existing != incoming else { continue }
            if isScrolledBack {
                let existingIsBadge = Self.isTransientScrollIndicator(existing.plainText)
                let incomingIsBadge = Self.isTransientScrollIndicator(incoming.plainText)
                // While viewing history, never overwrite a clean captured transcript row
                // with a transient scroll-back badge or mismatched edge overlay.
                if incomingIsBadge && !existingIsBadge { continue }
                if existing.plainText != incoming.plainText && !existingIsBadge { continue }
            }
            bodyRows[idx] = incoming
            firstDirty = firstDirty ?? idx
            lastDirty = idx + 1
        }
        if let firstDirty, let lastDirty {
            update.dirtyRowRange = firstDirty..<lastDirty
        }
        lastLiveRows = live
        return update
    }

    private mutating func applyAlternateShift(
        shift: Int,
        bands: TerminalPinnedBands,
        live: [TerminalStyledRow]
    ) -> TerminalRowStoreUpdate {
        var update = TerminalRowStoreUpdate()

        // If pinned bands were just discovered (e.g. first shift on an alt-screen TUI),
        // strip those pinned rows out of the initial bodyRows snapshot cleanly so they
        // never duplicate inside the scrolling canvas.
        if bands != activeBands {
            if activeBands.isEmpty, bodyRows.count == lastLiveRows.count, liveWindowStart == 0 {
                bodyRows = Self.sliceBody(bodyRows, bands: bands)
            } else {
                // Trim or re-anchor when a footer/header band grew or shrank.
                let deltaTop = bands.top - activeBands.top
                if deltaTop > 0, liveWindowStart + deltaTop <= bodyRows.count {
                    bodyRows.removeSubrange(liveWindowStart..<(liveWindowStart + deltaTop))
                }
                let deltaBottom = bands.bottom - activeBands.bottom
                if deltaBottom > 0 {
                    let oldBodyLen = max(0, viewportRows - activeBands.top - activeBands.bottom)
                    let cutEnd = min(bodyRows.count, liveWindowStart + oldBodyLen)
                    let cutStart = max(liveWindowStart, cutEnd - deltaBottom)
                    if cutStart < cutEnd {
                        bodyRows.removeSubrange(cutStart..<cutEnd)
                    }
                }
            }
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
        let targetStart = liveWindowStart - shift
        var newlyPrependedCount = 0

        if targetStart < 0 {
            let prependCount = -targetStart
            let prepended = Array(newBody.prefix(min(prependCount, newBody.count)))
            let padding = Array(repeating: TerminalStyledRow.empty, count: max(0, prependCount - prepended.count))
            bodyRows.insert(contentsOf: prepended + padding, at: 0)
            update.prependedTopRows = prependCount
            newlyPrependedCount = prependCount
            liveWindowStart = 0
        } else {
            liveWindowStart = targetStart
        }

        let requiredEnd = liveWindowStart + newBody.count
        let newlyAppendedStart: Int
        if requiredEnd > bodyRows.count {
            newlyAppendedStart = bodyRows.count
            let appendCount = requiredEnd - bodyRows.count
            bodyRows.append(contentsOf: Array(repeating: .empty, count: appendCount))
            update.appendedBottomRows = appendCount
        } else {
            newlyAppendedStart = bodyRows.count
        }

        // Write newly revealed rows unconditionally, and preserve already-captured clean
        // transcript rows in the overlap region so ephemeral edge overlays (such as agy's
        // right-aligned `↓ NN lines` scroll badge or bottom-edge blanking) can never stamp
        // over real history rows that were already captured.
        let atLiveBottom = shift < 0
            && requiredEnd >= previousBodyCount
            && !Self.isTransientScrollIndicator(newBody.last?.plainText ?? "")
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
            let existing = bodyRows[idx]
            if isNewlyAppended {
                if existing != incoming {
                    bodyRows[idx] = incoming
                    firstDirty = firstDirty ?? idx
                    lastDirty = idx + 1
                }
                continue
            }
            let incomingIsBadge = Self.isTransientScrollIndicator(incoming.plainText)
            let existingIsBadge = Self.isTransientScrollIndicator(existing.plainText)
            if incomingIsBadge && !existingIsBadge {
                continue
            }
            if atLiveBottom {
                // Live bottom is visible (streaming or returned to bottom): accept in-place
                // updates (e.g. spinner -> completed tool summary) unless it's a scroll badge.
                if existing != incoming {
                    bodyRows[idx] = incoming
                    firstDirty = firstDirty ?? idx
                    lastDirty = idx + 1
                }
            } else {
                // Overlap with already-captured history: keep clean existing text intact,
                // refresh styles when plainText matches, and self-heal any earlier badge row.
                let canOverwrite = existingIsBadge || existing.plainText == incoming.plainText
                if canOverwrite, existing != incoming {
                    bodyRows[idx] = incoming
                    firstDirty = firstDirty ?? idx
                    lastDirty = idx + 1
                }
            }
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
                    update.trimmedTopRows = trim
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
                    update.trimmedTopRows = trimTop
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
        lastLiveRows = live
        return update
    }

    // MARK: - Helpers

    /// Detects ephemeral TUI scroll-position badges painted inside the scrolling region
    /// (e.g. `↓ 56 lines`, `↑ 12 lines`, `↓ 1 line`, `↓ 3 more lines`, `↓ Scroll to bottom`).
    static func isTransientScrollIndicator(_ plainText: String) -> Bool {
        let trimmed = plainText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 48 else { return false }
        guard trimmed.hasPrefix("↓") || trimmed.hasPrefix("↑") else { return false }
        let rest = trimmed.dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
        guard !rest.isEmpty else { return false }
        if rest.contains("line") || rest.contains("scroll") || rest.contains("more")
            || rest.contains("below") || rest.contains("above") || rest.contains("bottom")
        {
            return true
        }
        return false
    }

    /// Anchors `newBody` directly against already-stored `bodyRows` around `anchor`, returning
    /// the exact `liveWindowStart` index in `bodyRows` when a unique majority of substantive
    /// lines agrees (and beats any runner-up offset by at least 2 votes).
    private static func matchWindowStart(
        newBody: [String],
        in bodyRows: [TerminalStyledRow],
        near anchor: Int
    ) -> Int? {
        let bodyLen = newBody.count
        guard bodyLen >= 2, !bodyRows.isEmpty else { return nil }
        let searchStart = max(0, anchor - bodyLen * 2)
        let searchEnd = min(bodyRows.count, anchor + bodyLen * 3)
        guard searchEnd - searchStart >= 2 else { return nil }

        let slicePlain = bodyRows[searchStart..<searchEnd].map(\.plainText)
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
        columns: Int
    ) -> [TerminalStyledRow] {
        guard count > 0, columns > 0 else { return [] }
        var buckets = [[TerminalStyledRun]](repeating: [], count: count)
        for span in spans where !span.text.isEmpty {
            guard buckets.indices.contains(span.row), (0..<columns).contains(span.column) else { continue }
            let width = span.cellWidth ?? span.text.reduce(0) { $0 + CmuxCellWidth.of($1) }
            guard width > 0, width <= columns - span.column else { continue }
            var text = span.text
            if text.utf8.count > width, text.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) {
                text = String(text.prefix(width))
            }
            buckets[span.row].append(
                TerminalStyledRun(column: span.column, width: width, text: text, style: span.style))
        }
        return buckets.map { runs in
            let sorted = runs.count > 1 ? runs.sorted { $0.column < $1.column } : runs
            return TerminalStyledRow(runs: sorted)
        }
    }

    private static func clip(_ row: TerminalStyledRow, to columns: Int) -> TerminalStyledRow {
        guard row.runs.contains(where: { $0.column + $0.width > columns }) else { return row }
        var kept: [TerminalStyledRun] = []
        for run in row.runs where run.column < columns {
            if run.column + run.width <= columns {
                kept.append(run)
                continue
            }
            guard run.text.reduce(0, { $0 + CmuxCellWidth.of($1) }) == run.width else { continue }
            var edge = run.column
            var text = ""
            for cluster in run.text {
                let w = CmuxCellWidth.of(cluster)
                guard edge + w <= columns else { break }
                text.append(cluster)
                edge += w
            }
            if !text.isEmpty {
                kept.append(TerminalStyledRun(column: run.column, width: edge - run.column, text: text, style: run.style))
            }
        }
        return TerminalStyledRow(runs: kept)
    }
}
