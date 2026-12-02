import Testing

@testable import Heeler

/// The terminal always fills the view's width. A Host that keeps fewer columns
/// than the view could show raises the cell size until its columns span the
/// width, so the text size is a floor and nothing is left blank at the side.
/// The cell model is a monospace face 0.6 em wide at three pixels a point,
/// rounded up to whole pixels as a surface measures it.
@MainActor
@Suite("Terminal width fit", .timeLimit(.minutes(1)))
struct TerminalWidthFitTests {
    nonisolated static let percents = [70, 80, 85, 100, 160]
    nonisolated static let widths: [(name: String, pixels: Int)] = [("390 pt phone", 1170), ("iPad", 3072)]

    static func baseSize(_ percent: Int) -> Float {
        TerminalZoomSettings.clamped(TerminalZoomSettings.defaultFontSize * Float(percent) / 100)
    }

    static func cellPixels(_ size: Float) -> Int {
        Int((Double(size) * 0.6 * 3).rounded(.up))
    }

    /// What the Host paints into the width: the columns it keeps of the ones asked for.
    static func hostPaint(_ settled: Settled, cap: Int, viewPixels: Int) -> Int {
        min(settled.columns, cap) * settled.cellPixels
    }

    struct Settled {
        var size: Float
        var columns: Int
        var cellPixels: Int
        var spanPixels: Int
    }

    /// Applies the fit the way the view does after each measurement, until it holds.
    static func settle(percent: Int, viewPixels: Int, cap: Int?, from start: Float? = nil) -> Settled {
        let base = baseSize(percent)
        var size = start ?? base
        for _ in 0..<12 {
            let next = TerminalWidthFit.fontSize(
                base: base, current: size, cellPixels: cellPixels(size), viewPixels: viewPixels, cap: cap)
            guard next != size else { break }
            size = next
        }
        let cell = cellPixels(size)
        let columns = viewPixels / cell
        return Settled(size: size, columns: columns, cellPixels: cell, spanPixels: columns * cell)
    }

    @Test("with no cap the text size is the size and the grid spans the width within one cell", arguments: percents)
    func noCapKeepsTheBaseSize(percent: Int) {
        for width in Self.widths {
            let settled = Self.settle(percent: percent, viewPixels: width.pixels, cap: nil)
            #expect(settled.size == Self.baseSize(percent), "\(width.name) at \(percent)%")
            #expect(width.pixels - settled.spanPixels < settled.cellPixels, "\(width.name) at \(percent)%")
        }
    }

    @Test("a cap above the columns that fit leaves the size alone", arguments: percents)
    func aRoomyCapKeepsTheBaseSize(percent: Int) {
        for width in Self.widths {
            let natural = width.pixels / Self.cellPixels(Self.baseSize(percent))
            let settled = Self.settle(percent: percent, viewPixels: width.pixels, cap: natural + 40)
            #expect(settled.size == Self.baseSize(percent), "\(width.name) at \(percent)%")
        }
    }

    @Test("a cap below the columns that fit grows the cell until the capped columns fill the width", arguments: percents)
    func aTightCapGrowsTheCell(percent: Int) {
        for width in Self.widths {
            let cap = 60
            let natural = width.pixels / Self.cellPixels(Self.baseSize(percent))
            guard natural > cap else { continue }
            let settled = Self.settle(percent: percent, viewPixels: width.pixels, cap: cap)
            #expect(settled.size > Self.baseSize(percent), "\(width.name) at \(percent)%")
            #expect(settled.columns <= cap, "\(width.name) at \(percent)%")
            #expect(width.pixels - settled.spanPixels < settled.cellPixels, "\(width.name) at \(percent)%")
            let painted = Self.hostPaint(settled, cap: cap, viewPixels: width.pixels)
            #expect(width.pixels - painted < settled.cellPixels, "\(width.name) at \(percent)%")
        }
    }

    @Test("the cell lands on the narrowest one that stays under the cap, so no column the Host can supply is lost")
    func theCellIsTheNarrowestThatFits() {
        for (percent, pixels, cap) in [(70, 1170, 60), (80, 1170, 60), (50, 3072, 300), (70, 3072, 60), (85, 1170, 90)] {
            let settled = Self.settle(percent: percent, viewPixels: pixels, cap: cap)
            #expect(settled.cellPixels == (pixels + cap - 1) / cap, "\(pixels) px, cap \(cap) at \(percent)%")
        }
        let phone = Self.settle(percent: 70, viewPixels: 1170, cap: 60)
        #expect(phone.cellPixels == 20)
        #expect(phone.columns == 58)
    }

    @Test("the Host's 300 column limit on an iPad at 50% fills the width")
    func theHostLimitOnAnIPad() {
        let settled = Self.settle(percent: 50, viewPixels: 3072, cap: 300)
        #expect(settled.columns <= 300)
        #expect(3072 - settled.spanPixels < settled.cellPixels)
        #expect(settled.size > Self.baseSize(50))
    }

    @Test("a view that narrows from a fitted size comes down to the narrower cell, and holds there")
    func aNarrowerViewShrinksTheFittedCell() {
        let wide = Self.settle(percent: 70, viewPixels: 3072, cap: 60)
        #expect(wide.cellPixels == 52)
        let narrow = Self.settle(percent: 70, viewPixels: 1170, cap: 60, from: wide.size)
        #expect(narrow.cellPixels == 20)
        #expect(narrow.columns == 58)
        #expect(narrow.size >= Self.baseSize(70))
        let again = TerminalWidthFit.fontSize(
            base: Self.baseSize(70), current: narrow.size, cellPixels: narrow.cellPixels, viewPixels: 1170, cap: 60)
        #expect(again == narrow.size)
    }

    @Test("a fitted size holds when measured again, so the fit never ratchets")
    func aFittedSizeHolds() {
        let settled = Self.settle(percent: 70, viewPixels: 1170, cap: 80)
        let again = TerminalWidthFit.fontSize(
            base: Self.baseSize(70), current: settled.size, cellPixels: settled.cellPixels, viewPixels: 1170, cap: 80)
        #expect(again == settled.size)
    }

    @Test("lifting the cap returns to the text size")
    func liftingTheCapReturnsToTheBase() {
        let settled = Self.settle(percent: 70, viewPixels: 1170, cap: 60)
        let released = TerminalWidthFit.fontSize(
            base: Self.baseSize(70), current: settled.size, cellPixels: settled.cellPixels, viewPixels: 1170, cap: nil)
        #expect(released == Self.baseSize(70))
    }

    @Test("a cap is the Host's columns when they are fewer than asked and the size is this view's")
    func aCapComesFromAShortGrid() {
        func report(server: Int?, local: Int?, owner: String? = nil, client: String? = "me") -> TerminalSizeReport {
            var report = TerminalSizeReport()
            report.server = server.map { .init(columns: $0, rows: 30) }
            report.local = local.map { .init(columns: $0, rows: 30) }
            report.owner = owner
            report.client = client
            return report
        }
        #expect(TerminalWidthFit.cap(in: report(server: 111, local: 140)) == 111)
        #expect(TerminalWidthFit.cap(in: report(server: 140, local: 140)) == nil)
        #expect(TerminalWidthFit.cap(in: report(server: 150, local: 140)) == nil)
        #expect(TerminalWidthFit.cap(in: report(server: nil, local: 140)) == nil)
        #expect(TerminalWidthFit.cap(in: report(server: 111, local: 140, owner: "me")) == 111)
        #expect(TerminalWidthFit.cap(in: report(server: 111, local: 140, owner: "other")) == nil)
    }
}
