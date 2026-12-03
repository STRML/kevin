import GhosttyTerminal
import Testing
import UIKit

@testable import Heeler

/// The terminal keeps the text size configured in Settings so widening the
/// view (such as unfolding Duo Outer -> Inner -> Landscape) grows columns and
/// rows to use the available screen area instead of enlarging the font.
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

    @Test("a cap below the columns that fit keeps the base font size instead of zooming up", arguments: percents)
    func aTightCapKeepsTheBaseSize(percent: Int) {
        for width in Self.widths {
            let cap = 60
            let natural = width.pixels / Self.cellPixels(Self.baseSize(percent))
            guard natural > cap else { continue }
            let settled = Self.settle(percent: percent, viewPixels: width.pixels, cap: cap)
            #expect(settled.size == Self.baseSize(percent), "\(width.name) at \(percent)%")
            #expect(settled.columns == natural, "\(width.name) at \(percent)%")
        }
    }

    @Test("expanding from Duo Outer to Duo Inner Portrait and Landscape keeps the base font size and grows columns")
    func expandingViewportIncreasesColumnsAtConstantBaseSize() {
        let base = Self.baseSize(70)
        let outer = Self.settle(percent: 70, viewPixels: 1398, cap: 75) // 466 pt @ 3x
        let innerPortrait = Self.settle(percent: 70, viewPixels: 2007, cap: 75, from: outer.size) // 669 pt @ 3x
        let innerLandscape = Self.settle(percent: 70, viewPixels: 2853, cap: 75, from: innerPortrait.size) // 951 pt @ 3x

        #expect(outer.size == base)
        #expect(innerPortrait.size == base)
        #expect(innerLandscape.size == base)
        #expect(innerPortrait.columns > outer.columns)
        #expect(innerLandscape.columns > innerPortrait.columns)
    }

    @Test(arguments: percents)
    func hostColumnsNeverExceedTheDrawableWidth(percent: Int) {
        for pixels in [1170, 1206, 1290, 1398, 2007, 2853, 3072] {
            let drawable = pixels - 16
            for cap in 40...200 where cap < drawable / Self.cellPixels(Self.baseSize(percent)) {
                let settled = Self.settle(percent: percent, viewPixels: drawable, cap: cap)
                #expect(settled.size == Self.baseSize(percent))
                #expect(cap * settled.cellPixels <= drawable, "\(pixels) px at \(percent)%, Host \(cap)")
            }
        }
    }

    @Test("the Host's 300 column limit on an iPad at 50% keeps the base font size")
    func theHostLimitOnAnIPad() {
        let settled = Self.settle(percent: 50, viewPixels: 3072, cap: 300)
        #expect(settled.size == Self.baseSize(50))
        #expect(settled.columns > 300)
    }

    @Test("any enlarged starting font returns cleanly to base when settled")
    func enlargedStartingSizeReturnsToBase() {
        let base = Self.baseSize(70)
        let narrow = Self.settle(percent: 70, viewPixels: 1170, cap: 60, from: 24)
        #expect(narrow.size == base)
        let again = TerminalWidthFit.fontSize(
            base: base, current: narrow.size, cellPixels: narrow.cellPixels, viewPixels: 1170, cap: 60)
        #expect(again == base)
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

    @Test func synchronousHostColumnCapsLeaveTheBaseFontUnchanged() async {
        let controller = SynchronousController()
        let view = controller.view
        view.applyHostColumnCap(60)
        controller.deliver(cell: 13)
        await controller.drain()
        #expect(controller.writes.isEmpty)
        #expect(view.appliedFontSize == 7)

        view.bounds.size.width = 300
        view.applyHostColumnCap(50)
        await controller.drain()
        #expect(controller.writes.isEmpty)
        #expect(view.appliedFontSize == 7)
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
        await controller.drain()
        #expect(view.appliedFontSize == 10)
        #expect(view.appliedFontFamily == "Menlo")
        #expect(controller.maxDepth == 1)
        #expect(controller.writes.last?.size == 10)
        #expect(controller.writes.last?.family == "Menlo")
    }

    @Test func neighboringZoomValuesAndColumnCapsStayStable() async {
        let controller = SynchronousController()
        let view = controller.view
        for scale: Float in [0.849, 0.85] {
            #expect(!view.applyFontSize(TerminalZoomSettings.defaultFontSize * scale))
        }
        view.applyHostColumnCap(60)
        controller.deliver(cell: 17)
        await controller.drain()
        #expect(controller.writes.isEmpty)
        view.applyHostColumnCap(45)
        await controller.drain()
        #expect(controller.writes.isEmpty)
    }

    @Test func duoOuterInnerAndLandscapeGrowColumnsAndRowsAtConstantFontSize() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let owner = UIViewController()
        var reports: [(cols: Int, rows: Int)] = []
        let view = TerminalScreenView.makeConfiguredTerminal(
            onSizeChanged: { cols, rows in reports.append((cols, rows)) },
            fontSize: 9)
        let previousWindow = scene.keyWindow
        window.rootViewController = owner
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKeyAndVisible()
        }

        func measureViewport(_ size: CGSize) async throws -> (cols: Int, rows: Int) {
            let beforeCount = reports.count
            window.frame = CGRect(origin: .zero, size: size)
            view.frame = CGRect(origin: .zero, size: size)
            if view.superview == nil { owner.view.addSubview(view) }
            window.layoutIfNeeded()
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let grid = view.gridPointMapper
                if reports.count > beforeCount,
                   let latest = reports.last,
                   latest.cols == grid.columns,
                   latest.rows == grid.rows
                {
                    return latest
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return (view.gridPointMapper.columns, view.gridPointMapper.rows)
        }

        let outer = try await measureViewport(CGSize(width: 466, height: 678))
        // Simulate a host reporting the narrower Duo Outer column count during unfold/rotation.
        view.applyHostColumnCap(outer.cols)
        let innerPortrait = try await measureViewport(CGSize(width: 669, height: 951))
        let innerLandscape = try await measureViewport(CGSize(width: 951, height: 669))

        #expect(view.appliedFontSize == 9)
        #expect(innerPortrait.cols > outer.cols)
        #expect(innerPortrait.rows > outer.rows)
        #expect(innerLandscape.cols > innerPortrait.cols)
        #expect(innerLandscape.rows < innerPortrait.rows)
        #expect(innerLandscape.rows > 12)
    }

    @Test func keptSurfaceReconcilesSettledGridWhenReattachedAfterBoundsChange() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let owner = UIViewController()
        var reports: [(cols: Int, rows: Int)] = []
        let view = TerminalScreenView.makeConfiguredTerminal(
            onSizeChanged: { cols, rows in reports.append((cols, rows)) },
            fontSize: 9)
        let previousWindow = scene.keyWindow
        window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        view.frame = window.bounds
        owner.view.addSubview(view)
        window.rootViewController = owner
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKeyAndVisible()
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while reports.isEmpty, ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let initial = try #require(reports.last)

        // Detach callbacks while retained offscreen, resize to Duo Inner, then reattach.
        view.updateCallbacks(
            onSizeChanged: nil, onViewportTextChanged: nil,
            onSend: nil, onScroll: nil, onPaste: nil)
        window.frame = CGRect(x: 0, y: 0, width: 669, height: 951)
        view.frame = window.bounds
        window.layoutIfNeeded()
        while view.gridPointMapper.columns <= initial.cols, ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view.gridPointMapper.columns > initial.cols)

        var reconciled: [(cols: Int, rows: Int)] = []
        view.updateCallbacks(
            onSizeChanged: { cols, rows in reconciled.append((cols, rows)) },
            onViewportTextChanged: nil, onSend: nil, onScroll: nil, onPaste: nil)
        view.reportCurrentGridIfNeeded()
        let lastReconciled = try #require(reconciled.last)
        #expect(lastReconciled.cols == view.gridPointMapper.columns)
        #expect(lastReconciled.rows == view.gridPointMapper.rows)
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
            previousColumns = reported
        }
    }
}
