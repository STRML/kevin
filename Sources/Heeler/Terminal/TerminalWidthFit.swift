import Foundation

/// A terminal fills the width of its view. A Host that keeps fewer columns
/// than the view could show leaves the rest of the width blank, so the cell
/// grows until those columns span it, and the text size set in Settings is the
/// floor the cell never goes under.
enum TerminalWidthFit {
    static let largestSize: Float = 72
    /// A newly rasterized cell can measure 3% wider than the current pitch predicts.
    /// Budget that uncertainty before changing the visible surface.
    private static let growthPitchRatio = 1.03

    /// The columns the Host keeps when it answers with fewer than the view
    /// asked for and the size is this view's to set; nil otherwise. A size
    /// another client holds is shown as it is (ADR 0053), never fitted.
    static func cap(in report: TerminalSizeReport) -> Int? {
        guard !report.isSetElsewhere, let server = report.server, let local = report.local,
            server.columns > 0, server.columns < local.columns
        else { return nil }
        return server.columns
    }

    /// `viewPixels` is the drawable grid width after padding. Host output still
    /// uses its last acknowledged column count while a resize is in flight.
    /// An already measured cell can use the full limit. A new size leaves room
    /// for the measured pitch to land above the estimate.
    static func fontSize(base: Float, current: Float, cellPixels: Int, viewPixels: Int, cap: Int?) -> Float {
        guard let cap, cap > 0, cellPixels > 0, current > 0, viewPixels > 0 else { return base }
        let baseCell = Double(cellPixels) * Double(base) / Double(current)
        guard Int(Double(viewPixels) / baseCell) > cap else { return base }
        let limit = viewPixels / cap
        let target = Int(Double(limit) / growthPitchRatio)
        guard target > 0 else { return base }
        if (target...limit).contains(cellPixels) { return current }
        let aimed = Float(Double(current) * Double(target) / Double(cellPixels))
        return min(max(aimed, base), largestSize)
    }
}
