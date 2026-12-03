import GhosttyTerminal
import Testing
import UIKit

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

    @Test("a cap below the columns that fit grows the cell until all capped columns fit the width", arguments: percents)
    func aTightCapGrowsTheCell(percent: Int) {
        for width in Self.widths {
            let cap = 60
            let natural = width.pixels / Self.cellPixels(Self.baseSize(percent))
            guard natural > cap else { continue }
            let settled = Self.settle(percent: percent, viewPixels: width.pixels, cap: cap)
            #expect(settled.size > Self.baseSize(percent), "\(width.name) at \(percent)%")
            #expect(settled.columns >= cap, "\(width.name) at \(percent)%")
            #expect(width.pixels - settled.spanPixels < settled.cellPixels, "\(width.name) at \(percent)%")
            let spare = width.pixels - cap * settled.cellPixels
            #expect((0..<cap).contains(spare), "\(width.name) at \(percent)%")
        }
    }

    @Test("the cell lands on the widest one that fits all host columns, so no column the Host can supply is lost")
    func theCellIsTheWidestThatFits() {
        for (percent, pixels, cap) in [(70, 1170, 60), (80, 1170, 60), (50, 3072, 300), (70, 3072, 60), (85, 1170, 90)] {
            let settled = Self.settle(percent: percent, viewPixels: pixels, cap: cap)
            #expect(settled.cellPixels == pixels / cap, "\(pixels) px, cap \(cap) at \(percent)%")
        }
        let phone = Self.settle(percent: 70, viewPixels: 1170, cap: 60)
        #expect(phone.cellPixels == 19)
        #expect(phone.columns == 61)
    }

    @Test(arguments: percents)
    func hostColumnsNeverExceedTheDrawableWidth(percent: Int) {
        for pixels in [1170, 1206, 1290, 1398, 2007, 2853, 3072] {
            let drawable = pixels - 16
            for cap in 40...200 where cap < drawable / Self.cellPixels(Self.baseSize(percent)) {
                let settled = Self.settle(percent: percent, viewPixels: drawable, cap: cap)
                #expect(cap * settled.cellPixels <= drawable, "\(pixels) px at \(percent)%, Host \(cap)")
            }
        }
    }

    @Test("the Host's 300 column limit on an iPad at 50% fills the width")
    func theHostLimitOnAnIPad() {
        let settled = Self.settle(percent: 50, viewPixels: 3072, cap: 300)
        #expect(settled.columns >= 300)
        #expect(3072 - settled.spanPixels < settled.cellPixels)
        #expect(settled.size > Self.baseSize(50))
    }

    @Test("a view that narrows from a fitted size comes down to the narrower cell, and holds there")
    func aNarrowerViewShrinksTheFittedCell() {
        let wide = Self.settle(percent: 70, viewPixels: 3072, cap: 60)
        #expect(wide.cellPixels == 51)
        let narrow = Self.settle(percent: 70, viewPixels: 1170, cap: 60, from: wide.size)
        #expect(narrow.cellPixels == 19)
        #expect(narrow.columns == 61)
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

    /// The real controller calls back through terminalDidResize before its font setter returns.
    /// Stop a nested write in the fake so the unfixed regression reports a failure without exhausting the stack.
    @MainActor private final class SynchronousController {
        let view = TerminalScreenView.makeConfiguredTerminal(fontSize: 7)
        var writes: [(size: Float, family: String?)] = []
        var maxDepth = 0
        var depth = 0
        var accepts = true
        var sendsNewCellImmediately = true
        var measuredCell: (Float) -> Int = { Int((Double($0) * 1.8 - 0.0001).rounded(.up)) }

        init() {
            view.traitOverrides.displayScale = 3
            view.bounds.size = CGSize(width: 390, height: 500)
            view.writeTerminalFont = { [weak self] size, family in
                guard let self else { return false }
                depth += 1
                defer { depth -= 1 }
                maxDepth = max(maxDepth, depth)
                writes.append((size, family))
                guard depth == 1 else { return false }
                // The first action can still carry the old cell. The second carries the new one.
                deliver(cell: 13)
                if sendsNewCellImmediately { deliver(cell: accepts ? measuredCell(size) : 13) }
                return accepts
            }
        }

        func deliver(cell: Int) {
            view.terminalDidResize(TerminalGridMetrics(columns: 60, rows: 30, widthPixels: 1170,
                heightPixels: 900, cellWidthPixels: UInt32(cell), cellHeightPixels: 30))
        }

        func drain() async {
            for _ in 0..<16 {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
        }
    }

    @Test func synchronousGhosttyMetricsAreCoalescedAfterTheConfigurationReturns() async {
        let controller = SynchronousController()
        let view = controller.view
        view.applyHostColumnCap(60)
        controller.deliver(cell: 13)
        #expect(controller.writes.isEmpty, "Ghostty is still delivering the metrics action")
        await controller.drain()
        #expect(controller.maxDepth == 1)
        #expect(controller.writes.count == 1)
        #expect(controller.writes.last.map { controller.measuredCell($0.size) } == 19)
        controller.deliver(cell: 19)
        await controller.drain()
        #expect(controller.writes.count == 1, "Stable metrics must not reapply the configuration")

        view.bounds.size.width = 300
        view.applyHostColumnCap(50)
        await controller.drain()
        #expect(controller.writes.last.map { controller.measuredCell($0.size) } == 17)
        #expect(controller.maxDepth == 1)
    }

    @Test func oldMetricsInsideTheSetterDoNotSpendTheWholeFitBudget() async {
        let controller = SynchronousController()
        controller.sendsNewCellImmediately = false
        controller.deliver(cell: 13)
        controller.view.applyHostColumnCap(60)
        await controller.drain()
        for _ in 0..<10 {
            controller.deliver(cell: 13)
            await controller.drain()
        }
        #expect(controller.writes.count == 1, "Only the old cell has been reported")
        controller.deliver(cell: 19)
        await controller.drain()
        #expect(controller.writes.count == 1, "The delayed real cell is already the target")
        controller.sendsNewCellImmediately = true
        controller.view.applyHostColumnCap(45)
        await controller.drain()
        #expect(controller.writes.last.map { controller.measuredCell($0.size) } == 25)
    }

    @Test func fontSettingsCannotReenterTheWriterAndARefusalCanBeRetried() async throws {
        let controller = SynchronousController()
        let view = controller.view
        view.applyHostColumnCap(60)
        await controller.drain()
        controller.accepts = false
        #expect(!view.applyFontSize(10))
        #expect(!view.applyFontFamily("Menlo"))
        await controller.drain()
        #expect(controller.writes.count == 2)
        #expect(view.appliedFontSize == 7)
        #expect(view.appliedFontFamily == nil)
        controller.accepts = true
        #expect(view.applyFontSize(10))
        #expect(view.applyFontFamily("Menlo"))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while controller.writes.last.map({ controller.measuredCell($0.size) }) != 20, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(view.appliedFontSize == 10)
        #expect(view.appliedFontFamily == "Menlo")
        #expect(controller.maxDepth == 1)
        #expect(controller.writes.last.map { controller.measuredCell($0.size) } == 19)
    }

    @Test func neighboringZoomValuesAndAlternatingCellMeasurementsSettle() async throws {
        let controller = SynchronousController()
        let view = controller.view
        for scale: Float in [0.849, 0.85] {
            #expect(!view.applyFontSize(TerminalZoomSettings.defaultFontSize * scale))
        }
        var above = false
        controller.measuredCell = { _ in
            above.toggle()
            return above ? 20 : 18  // The requested cell is 19 pixels.
        }
        view.applyHostColumnCap(60)
        controller.deliver(cell: 18)
        await controller.drain()
        let settled = controller.writes.count
        #expect((2...6).contains(settled))
        #expect(controller.maxDepth == 1)
        for _ in 0..<10 { controller.deliver(cell: 18) }
        try await Task.sleep(for: .milliseconds(1100))
        #expect(controller.writes.count == settled)
        controller.measuredCell = { _ in 25 }
        view.applyHostColumnCap(45)
        await controller.drain()
        #expect(controller.writes.count > settled, "A genuine new cap starts a fresh fit")
    }

    @Test(arguments: [466, 669, 951], [100, 500])
    func delayedCellMeasurementKeepsTheLastHostColumnVisible(width: Int, delayMS: Int) async throws {
        let cap = width == 466 ? 60 : (width == 669 ? 80 : 95)
        let height = width == 466 ? 678 : (width == 669 ? 951 : 669)
        let view = TerminalScreenView.makeConfiguredTerminal(fontSize: 7)
        view.traitOverrides.displayScale = 3
        view.bounds.size = CGSize(width: width, height: height)
        let drawable = width * 3 - 16 // Ghostty's two 8 px padding edges on the Duo.
        var cell = 18
        var writes: [Float] = []
        func measure(_ pitch: Int) {
            cell = pitch
            view.terminalDidResize(.init(columns: UInt16(drawable / pitch), rows: 30, widthPixels: UInt32(width * 3),
                heightPixels: UInt32(height * 3), cellWidthPixels: UInt32(pitch), cellHeightPixels: 30))
        }
        view.writeTerminalFont = { size, _ in
            writes.append(size)
            measure(cell) // An old-width action inside the config write.
            return true
        }
        defer { view.writeTerminalFont = { _, _ in false } }
        measure(cell)
        view.applyHostColumnCap(cap)
        await Self.drainFit()
        let first = try #require(writes.first)
        try await Task.sleep(for: .milliseconds(delayMS))
        #expect(writes == [first], "An old cell cannot justify a second zoom while metrics are delayed")

        for _ in 0..<10 {
            let size = try #require(writes.last)
            // Metrics arrive 3% wider than the initial scaling estimate.
            measure(Int((18 * Double(size) / 7 * 1.03).rounded()))
            await Self.drainFit()
            if writes.last == size { break }
        }
        let mapper = view.gridPointMapper
        let end = mapper.gridOrigin.x + CGFloat(cap) * mapper.cellSize.width
        #expect(end <= CGFloat(width) - 8.0 / 3 + 0.001, "Check the Host's last column before any resize acknowledgement")
        #expect(mapper.columns >= cap)
        #expect(cell >= drawable / cap - 1, "Keep the readable fit when there is room to grow")
        let settled = writes
        measure(cell)
        try await Task.sleep(for: .milliseconds(1100))
        #expect(writes == settled, "Neither another metric nor the fit timers may zoom a settled view")
        print("WIDTH_CLIP width=\(width) delayMS=\(delayMS) host=\(cap) pitch=\(cell) right=\(end) limit=\(CGFloat(width)-8.0/3) writes=\(writes)")
    }

    private static func drainFit() async {
        for _ in 0..<12 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
    }

    @Test func aSmallerFontWhoseMeasuredCellStaysTooWideFallsBackAndHolds() async throws {
        let controller = SynchronousController()
        // Two different font requests rasterize to the same cell on the oversized side.
        controller.measuredCell = { $0 <= 7 ? 13 : 20 }
        controller.view.applyHostColumnCap(60)
        controller.deliver(cell: 13)
        await controller.drain()
        let deadline = ContinuousClock.now + .seconds(2)
        while controller.writes.last?.size != 7, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let settled = controller.writes.count
        #expect(controller.writes.last?.size == 7)
        let mapper = controller.view.gridPointMapper
        #expect(mapper.gridOrigin.x + 60 * mapper.cellSize.width <= 390 - mapper.gridOrigin.x)
        controller.deliver(cell: 13)
        try await Task.sleep(for: .milliseconds(1100))
        #expect(controller.writes.count == settled, "A quantized overshoot must not restart the zoom")
    }

    @Test func aHostWiderThanTheMinimumFontReceivesTheEngineGrid() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let owner = UIViewController()
        var reports: [Int] = []
        let view = TerminalScreenView.makeConfiguredTerminal(onSizeChanged: { cols, _ in reports.append(cols) }, fontSize: 12)
        view.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        owner.view.addSubview(view)
        window.rootViewController = owner
        window.isHidden = false
        defer { window.isHidden = true }
        view.applyHostColumnCap(400)
        var previousColumns: Int?
        for width in [466, 390] {
            view.frame.size.width = CGFloat(width)
            view.setNeedsLayout()
            view.layoutIfNeeded()
            let deadline = ContinuousClock.now + .seconds(4)
            while (reports.last == previousColumns || reports.last != view.gridPointMapper.columns), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let reported = try #require(reports.last)
            let grid = view.gridPointMapper
            #expect(reported == grid.columns && reported < 400 && reported != previousColumns)
            #expect(grid.gridOrigin.x + CGFloat(reported) * grid.cellSize.width <= CGFloat(width) - grid.gridOrigin.x + 0.001)
            #expect(view.appliedFontSize == 12)
            print("WIDTH_RESIZE width=\(width) host=400 reported=\(reported) pitch=\(grid.cellSize.width)")
            previousColumns = reported
        }
    }

    @Test func aChangingCapCannotResetThePerSecondSafetyLimit() async throws {
        let controller = SynchronousController()
        let view = controller.view
        controller.deliver(cell: 13)
        await controller.drain()
        for index in 0..<40 {
            view.applyHostColumnCap(index.isMultiple(of: 2) ? 60 : nil)
            await controller.drain()
        }
        #expect(controller.maxDepth == 1)
        #expect((1...6).contains(controller.writes.count), "A changing fit key must share the per-view budget")
        view.applyHostColumnCap(45)
        try await Task.sleep(for: .milliseconds(1150))
        await controller.drain()
        #expect(controller.writes.last.map { controller.measuredCell($0.size) } == 25)
        let settled = controller.writes.count
        controller.deliver(cell: 25)
        await controller.drain()
        #expect(controller.writes.count == settled)
    }
}
