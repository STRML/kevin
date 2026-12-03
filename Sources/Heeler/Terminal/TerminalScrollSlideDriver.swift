import CoreGraphics
import Foundation

/// Runs a ``TerminalScrollSlide`` against a live terminal: the finger moves the
/// picture at once, and each frame the Host sends that moved its rows takes
/// those rows off the offset once the frame is on screen. A frame it cannot
/// read a shift from eases the picture to the grid instead of guessing, and
/// a slide nothing moves for a moment eases away. Every wait ends on a deadline.
///
/// Times are offsets on any monotonic clock; the view feeds it display-link time.
@MainActor
final class TerminalScrollSlideDriver {
    struct Surface {
        /// The rows the terminal has parsed, top to bottom, or nil when unreadable.
        var rowTexts: () -> [String]?
        /// Changes when a new frame reaches the screen; nil when unknown.
        var frameToken: () -> String?
        var rowHeight: () -> CGFloat
        var rows: () -> Int
        /// Where the picture sits now, including an ease still running.
        var presentedOffset: () -> CGFloat
        /// Moves the picture; `easing` runs it to the offset over a short time.
        var show: (_ offset: CGFloat, _ easing: Bool) -> Void
        /// Whether a slide may run at all: the surface is on a cmux pane, on a
        /// screen that takes the wheel, and in a window.
        var isEligible: () -> Bool
        /// The rows a scroll leaves in place, which the view keeps still while
        /// the rest of the picture slides; empty puts them back. False when it
        /// cannot be done (no snapshot to cut them from): the slide then ends
        /// and the scroll goes on in whole rows, so no pinned row travels.
        var pin: (_ bands: TerminalPinnedBands) -> Bool
        /// A hash of the pixels now on screen for one row of the picture, nil
        /// when they cannot be read. A row whose text a frame changed shows
        /// the frame once this differs from what it was before.
        var rowPixels: (_ row: Int) -> Int?
        /// Whether output has reached the terminal lately enough that its rows
        /// may have changed. Reading the rows costs a few milliseconds, so a
        /// tick that no output precedes does not read them, unless the frame
        /// token moved: a frame was drawn, so the rows it shows are worth a read.
        var outputIsFresh: () -> Bool
        /// Optional compositing hooks: maps virtual drag offset to rubber-banded /
        /// edge-buffered offset, captures baseline pixels at gesture start, stitches
        /// departing rows when a host shift commits, and purges stale strips on redraw.
        var clampOffset: ((_ virtualOffset: CGFloat, _ rowHeight: CGFloat) -> CGFloat)? = nil
        var onSlideDidBegin: (() -> Void)? = nil
        var onCommitShift: ((_ shift: Int, _ rowHeight: CGFloat, _ bands: TerminalPinnedBands) -> Void)? = nil
        var onInvalidateComposite: (() -> Void)? = nil
    }

    /// The setting that turns the slide on. On by default with zero-gap
    /// edge-strip compositing; users can turn it off in Appearance settings
    /// to step in whole rows.
    nonisolated static let defaultsKey = "terminal.pixel-scrolling"

    /// On by default; turning it off steps scrolls in whole rows.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }
    /// How many display ticks a frame may take to show after its rows are read.
    /// The pixels reach the screen a display frame after the surface's token
    /// changes, and not by the same number of frames each time (the G2px gate
    /// measured 0 and 1), so the offset waits for the row's own pixels to
    /// change; the token and this many ticks are only the fallback.
    static let framesBeforeApply = 3
    /// How long after the last movement the picture goes back to the grid.
    static let settleAfter: Duration = .milliseconds(250)
    /// The most rows one frame may move: more is a redraw, not a scroll.
    static let maximumShift = 12
    /// A finger that has not moved for this long is taken as lifted: the touch
    /// ended without telling us.
    static let fingerStale: Duration = .seconds(3)

    private struct Pending {
        let rows: [String]
        let shift: Int
        let bands: TerminalPinnedBands
        let token: String?
        /// The row whose pixels a frame changes, and what they were on the last
        /// tick before the rows changed.
        var probe: (row: Int, before: Int)?
        var ticks = 0
        /// The tick the token was seen changed, for a frame with no probe row.
        var shownAtTick: Int?
    }

    private let surface: Surface
    private let matcher = RowShiftMatcher(maximumShift: maximumShift)
    private var slide: TerminalScrollSlide?
    private var baseline: [String]?
    private var pending: Pending?
    private var fingerDown = false
    private var gliding = false
    private var lastMovement: Duration = .zero
    private var bands = TerminalPinnedBands()
    /// The pixels of the first and last scrolling rows as of the last tick that
    /// saw no new rows: what a frame's row looked like before the frame, kept
    /// so a frame already on screen when its rows are read still shows as changed.
    private var idlePixels: [Int: Int] = [:]
    /// The row this tick already hashed for a frame's probe, so a compensation on the same tick keeps that
    /// read as the new baseline in place of hashing the row again.
    private var tickPixelRead: (row: Int, pixels: Int)?
    /// The frame token when those pixels were read, and how many more ticks to
    /// read them again: the pixels change only after the token does, a frame
    /// late at most, so an unmoved token needs no new read and a quiet screen
    /// costs the tick nothing.
    private var idleToken: String?
    private var idleRefreshes = 0
    /// Row reads still allowed without fresh output after the token moved: the
    /// rows can become readable a tick or two after the frame that holds them.
    private var rowReadAllowance = 0
    private static let rowReadsAfterToken = 2
    private var learnedRows: [String]?
    private var settledRows: [String]?
    /// Whether this screen's pinned rows are known, even if there are none. A
    /// touch on a screen where they are not only watches: the picture stays on
    /// the grid, the scroll goes in whole rows, and the first frame that moved
    /// rows teaches the next touch which rows to hold still.
    private var bandsKnown: Bool
    private var observing = false
    /// How many frames have taken their rows off the offset, for the gates.
    private(set) var compensations = 0

    init(surface: Surface, bandsKnown: Bool = false) {
        self.surface = surface
        self.bandsKnown = bandsKnown
    }

    /// Whether the display link has anything left to do.
    var needsTicks: Bool { slide != nil }

    /// The picture's offset now, for tests and the view.
    var offset: CGFloat { slide?.offset ?? 0 }

    func begin(at now: Duration) {
        fingerDown = true
        lastMovement = now
        let held = surface.presentedOffset()
        let startingFresh = slide == nil
        if slide == nil {
            let height = surface.rowHeight()
            guard height > 0, surface.rows() > 0 else { return }
            slide = TerminalScrollSlide(rowHeight: height, screenRows: surface.rows())
        }
        observing = !bandsKnown
        slide?.takeOver(offset: observing ? 0 : held)
        pending = nil
        baseline = surface.rowTexts()
        if startingFresh, let settledRows, baseline != settledRows {
            surface.onInvalidateComposite?()
        }
        settledRows = nil
        if !observing, !bands.isEmpty, !surface.pin(bands) { return cancel() }
        surface.onSlideDidBegin?()
        idlePixels = [:]
        idleToken = surface.frameToken()
        idleRefreshes = 1
        rowReadAllowance = 0
        captureIdlePixels()
    }

    func drag(by points: CGFloat, at now: Duration) {
        guard slide != nil else { return }
        lastMovement = now
        guard !observing else { return }
        let slidingUp = (slide?.offset ?? 0) < 0
        slide?.drag(by: points)
        if ((slide?.offset ?? 0) < 0) != slidingUp { forgetIdlePixels() }
        showOffset(easing: false)
    }

    /// The row the offset keeps in view changes sides when the drag reverses,
    /// and the band mask moves with it: pixels read before that carry the old
    /// mask, so they are no baseline, and a frame already waiting on its probe
    /// row would see the mask move as new pixels. The next quiet tick reads the
    /// baseline again; a frame waiting or arriving first waits on the token.
    private func forgetIdlePixels() {
        idlePixels = [:]
        idleToken = nil
        idleRefreshes = 0
        rowReadAllowance = 0
        pending?.probe = nil
    }

    /// The finger lifted; a glide may follow.
    func lift(gliding: Bool, at now: Duration) {
        fingerDown = false
        self.gliding = gliding
        lastMovement = now
    }

    func glideEnded(at now: Duration) {
        gliding = false
        lastMovement = now
    }

    /// Drops the slide where it stands, as a cancelled gesture or a new
    /// screen does, and puts the picture back on the grid.
    func cancel() {
        fingerDown = false
        gliding = false
        pending = nil
        guard slide != nil else { return }
        slide = nil
        forgetBands()
        surface.onInvalidateComposite?()
        surface.show(0, false)
        _ = surface.pin(bands)
    }

    private func forgetBands() {
        bands = TerminalPinnedBands()
        bandsKnown = false
    }

    /// Reads the screen between touches: when it moved by whole rows with some
    /// rows left in place, those are the pinned bands, known before the next
    /// touch begins. Calls come a moment after output, never during a slide.
    func learn() {
        guard slide == nil, let rows = surface.rowTexts() else { return }
        defer { learnedRows = rows }
        guard let before = learnedRows, rows != before else { return }
        surface.onInvalidateComposite?()
        guard rows.count == before.count else { return forgetBands() }
        var edges = TerminalPinnedBands.between(old: before, new: rows)
        if rows.count != surface.rows() { edges.bottom = 0 }
        switch matcher.match(old: scrolling(before, edges), new: scrolling(rows, edges)) {
        case .shift(let shift) where shift != 0:
            bands = edges
            bandsKnown = true
        case .shift:
            break
        case .ambiguous, .unmatched:
            forgetBands()
        }
    }

    /// One display tick. Returns whether another is needed.
    @discardableResult
    func tick(at now: Duration) -> Bool {
        guard slide != nil else { return false }
        tickPixelRead = nil
        guard surface.isEligible() else {
            cancel()
            return false
        }
        if pending != nil {
            applyPendingIfShown()
        } else {
            readNewFrame(at: now)
        }
        settleIfIdle(at: now)
        return slide != nil
    }

    private func readNewFrame(at now: Duration) {
        if rowReadAllowance > 0 {
            rowReadAllowance -= 1
        } else if baseline != nil, !surface.outputIsFresh(), surface.frameToken() == idleToken {
            return refreshIdlePixels()
        }
        guard let rows = surface.rowTexts() else { return }
        guard let baseline else {
            self.baseline = rows
            return
        }
        guard rows != baseline else { return refreshIdlePixels() }
        var edges = TerminalPinnedBands.between(old: baseline, new: rows)
        if rows.count != surface.rows() { edges.bottom = 0 }
        switch matcher.match(old: scrolling(baseline, edges), new: scrolling(rows, edges)) {
        case .shift(let shift) where shift != 0 && observing:
            self.baseline = rows
            bands = edges
            bandsKnown = true
            lastMovement = now
        case .shift(let shift) where shift != 0:
            let held = Pending(
                rows: rows, shift: shift, bands: edges, token: surface.frameToken(),
                probe: probe(old: baseline, new: rows, bands: edges))
            lastMovement = now
            if pixelsShown(held) == true { return commit(held) }
            pending = held
        case .shift:
            self.baseline = rows
        case .ambiguous, .unmatched:
            self.baseline = rows
            forgetBands()
            surface.onInvalidateComposite?()
            if !observing { easeBack() }
            observing = true
            lastMovement = now
        }
    }

    /// The rows between the pinned bands, which are the only ones that vote on
    /// how far a scroll moved: pinned rows all say zero and would outvote it.
    private func scrolling(_ rows: [String], _ bands: TerminalPinnedBands) -> [String] {
        let end = max(bands.top, rows.count - bands.bottom)
        return Array(rows[min(bands.top, rows.count)..<min(end, rows.count)])
    }

    /// Reads the idle pixels again once the frame token has moved and its rows
    /// are settled, on that tick and the next, since the pixels land up to a
    /// frame after the token. While rows may still arrive the pixels of the
    /// frame before the token stay the baseline: the new picture paired with
    /// the old text would hide the very change a late frame has to show.
    private func refreshIdlePixels() {
        let token = surface.frameToken()
        if token != idleToken {
            if idleToken != nil { rowReadAllowance = Self.rowReadsAfterToken }
            idleToken = token
            idleRefreshes = 2
        }
        guard rowReadAllowance == 0, idleRefreshes > 0 else { return }
        idleRefreshes -= 1
        captureIdlePixels()
    }

    /// Remembers the pixels of the scrolling row the offset keeps in view (the
    /// first when it slides down, the last when it slides up) while no frame is
    /// pending. A drag that reverses forgets it, and the next read takes the
    /// other end.
    private func captureIdlePixels(reusing read: (row: Int, pixels: Int)? = nil) {
        idlePixels = [:]
        let total = surface.rows()
        guard !observing, slide != nil, total > 0 else { return }
        let top = min(bands.top, total - 1)
        let bottom = max(top, total - 1 - bands.bottom)
        let row = (slide?.offset ?? 0) < 0 ? bottom : top
        if let read, read.row == row {
            idlePixels[row] = read.pixels
        } else if let pixels = surface.rowPixels(row) {
            idlePixels[row] = pixels
        }
    }

    /// The first scrolling row when the picture slides down, the last when it
    /// slides up: the end of the scrolling rows the offset keeps in view, since
    /// the band mask cuts the other end. A frame that left that row unchanged or
    /// blank, or one with no stored pixels for it, has no probe and waits on
    /// the token. The row's pixels from before the rows changed are the baseline,
    /// so a frame already on screen when its rows are read still counts as changed.
    private func probe(old: [String], new: [String], bands: TerminalPinnedBands) -> (row: Int, before: Int)? {
        let end = min(max(bands.top, new.count - bands.bottom), new.count, old.count)
        let first = min(bands.top, end)
        let slidingUp = (slide?.offset ?? 0) < 0
        let row = slidingUp ? end - 1 : first
        let changed = old.indices.contains(row) && new.indices.contains(row)
            && old[row] != new[row] && !new[row].allSatisfy(\.isWhitespace)
        guard changed, let before = idlePixels[row] else { return nil }
        return (row, before)
    }

    private func applyPendingIfShown() {
        guard var held = pending else { return }
        held.ticks += 1
        let onScreen = pixelsShown(held) ?? tokenShown(&held)
        let overdue = held.ticks >= Self.framesBeforeApply && (held.probe != nil || held.shownAtTick == nil)
        guard onScreen || overdue else {
            pending = held
            return
        }
        pending = nil
        commit(held)
    }

    private func commit(_ held: Pending) {
        baseline = held.rows
        compensations += 1
        let sameMask = held.bands == bands
        bands = held.bands
        guard surface.pin(bands) else { return cancel() }
        surface.onCommitShift?(held.shift, slide?.rowHeight ?? 0, bands)
        slide?.gridShifted(rows: held.shift)
        showOffset(easing: false)
        idleToken = surface.frameToken()
        idleRefreshes = 1
        rowReadAllowance = 0
        captureIdlePixels(reusing: sameMask ? tickPixelRead : nil)
    }

    ///Whether the probe row's pixels changed; nil when there is no probe.
    private func pixelsShown(_ held: Pending) -> Bool? {
        guard let probe = held.probe else { return nil }
        guard let pixels = surface.rowPixels(probe.row) else { return false }
        tickPixelRead = (probe.row, pixels)
        return pixels != probe.before
    }

    /// The fallback with no probe row: a display frame after the token changes.
    private func tokenShown(_ held: inout Pending) -> Bool {
        if held.shownAtTick == nil, surface.frameToken() != held.token { held.shownAtTick = held.ticks }
        return held.shownAtTick.map { held.ticks > $0 } ?? false
    }

    private func settleIfIdle(at now: Duration) {
        if fingerDown, now - lastMovement >= Self.fingerStale { fingerDown = false }
        guard !fingerDown, !gliding, pending == nil, now - lastMovement >= Self.settleAfter else { return }
        settledRows = baseline
        learnedRows = baseline
        if !observing { easeBack() }
        slide = nil
    }

    private func easeBack() {
        slide?.abandon()
        surface.show(0, true)
    }

    private func showOffset(easing: Bool) {
        let raw = slide?.offset ?? 0
        let shown = surface.clampOffset?(raw, slide?.rowHeight ?? 0) ?? raw
        surface.show(shown, easing)
    }
}
