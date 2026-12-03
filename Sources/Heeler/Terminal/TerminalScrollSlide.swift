import CoreGraphics
import Foundation

/// Where the drawn grid sits under the finger while scroll units are still on
/// their way to the Host. The finger moves the picture at once; a grid that
/// shows rows the finger already passed takes those rows off the offset, so
/// the content stays exactly where the finger put it.
struct TerminalScrollSlide: Equatable {
    let rowHeight: CGFloat
    let screenRows: Int
    /// Points the drawn grid is translated by; positive moves it down, the way
    /// a finger drags older content into view.
    private(set) var offset: CGFloat = 0
    /// Rows the grids have moved since the slide began; positive when older
    /// content arrived at the top.
    private(set) var shownRows = 0

    init(rowHeight: CGFloat, screenRows: Int) {
        self.rowHeight = rowHeight
        self.screenRows = screenRows
    }

    /// The offset never passes one screen either way.
    var limit: CGFloat { rowHeight * CGFloat(screenRows) }

    /// How far the content has moved from where it started.
    var displayed: CGFloat { CGFloat(shownRows) * rowHeight + offset }

    mutating func drag(by points: CGFloat) {
        offset = clamped(offset + points)
    }

    /// A grid arrived that moved its rows by this many (positive: older
    /// content now at the top) since the one before.
    mutating func gridShifted(rows: Int) {
        shownRows += rows
        offset = clamped(offset - CGFloat(rows) * rowHeight)
    }

    /// No grid is coming for what the finger asked: the offset goes. Returns
    /// the points it held, for the view to ease away.
    @discardableResult
    mutating func abandon() -> CGFloat {
        defer { offset = 0 }
        return offset
    }

    /// A new touch caught the picture where it was, mid-ease or not.
    mutating func takeOver(offset points: CGFloat) {
        offset = clamped(points)
    }

    /// Returns the edge-composited layer offset for this slide: 1:1 wherever
    /// cached edge strips cover the exposed gap, and rubber-banded smoothly ahead
    /// of buffered pixels (max `0.85 * rowHeight`).
    func compositedOffset(
        bufferedAbove: CGFloat,
        bufferedBelow: CGFloat,
        maxOverdragRows: CGFloat = TerminalScrollCompositeMath.defaultMaxOverdragRows
    ) -> CGFloat {
        TerminalScrollCompositeMath.compositedOffset(
            virtualOffset: offset,
            rowHeight: rowHeight,
            bufferedAbove: bufferedAbove,
            bufferedBelow: bufferedBelow,
            maxOverdragRows: maxOverdragRows)
    }

    private func clamped(_ value: CGFloat) -> CGFloat {
        min(max(value, -limit), limit)
    }
}

/// The glide after the finger lifts: the speed it left with decays until it is
/// too slow to see, and only then does the scroll end.
struct TerminalTouchMomentum: Equatable {
    static let minimumStart: CGFloat = 80
    static let maximumSpeed: CGFloat = 4_000
    static let stopBelow: CGFloat = 20
    static let longestFrame = 1.0 / 30.0
    /// Speed kept per millisecond (`UIScrollView`-like crisp deceleration).
    static let retention = 0.994

    private(set) var velocity: CGFloat

    init?(velocity: CGFloat) {
        guard abs(velocity) >= Self.minimumStart else { return nil }
        self.velocity = max(-Self.maximumSpeed, min(Self.maximumSpeed, velocity))
    }

    /// Points to move for a frame that lasted `elapsed` seconds, or nil once
    /// the glide is over.
    mutating func advance(elapsed: Double) -> CGFloat? {
        guard abs(velocity) >= Self.stopBelow else { return nil }
        let frame = min(Self.longestFrame, elapsed)
        let points = velocity * frame
        velocity *= pow(Self.retention, frame * 1_000)
        return points
    }
}

/// The rows at the top and bottom of a screen that a scroll leaves where they
/// are: a header, or the input box of a chat TUI. Read from two screens the
/// Host drew either side of a scroll.
struct TerminalPinnedBands: Equatable {
    var top = 0
    var bottom = 0

    var isEmpty: Bool { top == 0 && bottom == 0 }

    /// Rows that read alike at the same place on both screens, at the top and at
    /// the bottom, without the blank rows that end each run: a blank row at the
    /// edge of what scrolls says nothing about being pinned. A screen pair of
    /// different heights has no bottom band, and bands leaving less than two
    /// rows to scroll count as none.
    static func between(old: [String], new: [String]) -> TerminalPinnedBands {
        let count = min(old.count, new.count)
        var top = 0
        while top < count, old[top] == new[top] { top += 1 }
        while top > 0, isBlank(old[top - 1]) { top -= 1 }
        var bottom = 0
        if old.count == new.count {
            while bottom < count - top, old[count - 1 - bottom] == new[count - 1 - bottom] { bottom += 1 }
            while bottom > 0, isBlank(old[count - bottom]) { bottom -= 1 }
        }
        guard top + bottom <= count - 2 else { return TerminalPinnedBands() }
        return TerminalPinnedBands(top: top, bottom: bottom)
    }

    private static func isBlank(_ row: String) -> Bool {
        row.allSatisfy(\.isWhitespace)
    }
}
