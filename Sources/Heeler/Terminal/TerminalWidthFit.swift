import Foundation

/// A terminal keeps the text size configured in Settings so folding or
/// resizing the window (for example across Duo Outer, Duo Inner, and
/// landscape) expands both rows and columns across the available area instead
/// of magnifying the font to stretch fewer columns across a wider screen.
enum TerminalWidthFit {
    static let largestSize: Float = 72

    /// The columns the Host keeps when it answers with fewer than the view
    /// asked for and the size is this view's to set; nil otherwise. A size
    /// another client holds is shown as it is (ADR 0053), never fitted.
    static func cap(in report: TerminalSizeReport) -> Int? {
        guard !report.isSetElsewhere, let server = report.server, let local = report.local,
            server.columns > 0, server.columns < local.columns
        else { return nil }
        return server.columns
    }

    /// Returns the terminal font size to apply. Never scales above `base` so
    /// wider viewports expose more columns and rows rather than enlarging text.
    static func fontSize(base: Float, current: Float, cellPixels: Int, viewPixels: Int, cap: Int?) -> Float {
        _ = (current, cellPixels, viewPixels, cap)
        return base
    }
}
