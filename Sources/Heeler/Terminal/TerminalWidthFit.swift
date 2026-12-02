import Foundation

/// A terminal fills the width of its view. A Host that keeps fewer columns
/// than the view could show leaves the rest of the width blank, so the cell
/// grows until those columns span it, and the text size set in Settings is the
/// floor the cell never goes under.
enum TerminalWidthFit {
    static let largestSize: Float = 72
    private static let smallestStep: Float = 0.1

    /// The columns the Host keeps when it answers with fewer than the view
    /// asked for and the size is this view's to set; nil otherwise. A size
    /// another client holds is shown as it is (ADR 0053), never fitted.
    static func cap(in report: TerminalSizeReport) -> Int? {
        guard !report.isSetElsewhere, let server = report.server, let local = report.local,
            server.columns > 0, server.columns < local.columns
        else { return nil }
        return server.columns
    }

    /// The font size that makes `cap` columns fill `viewPixels`, given the size
    /// the surface has now and the cell it measured there. It is `base` while
    /// there is no cap or the cap is as wide as the base cell would need, and
    /// `current` once the cell is as wide as the cap needs, so measuring again
    /// never grows it. Short of that it aims at the narrowest such cell, whole
    /// pixels wide, so the Host keeps every column it can supply.
    static func fontSize(base: Float, current: Float, cellPixels: Int, viewPixels: Int, cap: Int?) -> Float {
        guard let cap, cap > 0, cellPixels > 0, current > 0, viewPixels > 0 else { return base }
        let baseCell = Double(cellPixels) * Double(base) / Double(current)
        guard Int(Double(viewPixels) / baseCell) > cap else { return base }
        let wanted = (viewPixels + cap - 1) / cap
        guard cellPixels < wanted else { return current }
        let grown = Float(Double(current) * Double(wanted) / Double(cellPixels))
        return min(max(grown, current + smallestStep), largestSize)
    }
}
