import CoreGraphics
import Foundation
import Testing
import QuartzCore
import UIKit

@testable import Heeler

/// The slide on a real terminal view: the finger moves the picture at once, a
/// frame that moved rows takes them off the offset, and a picture nothing
/// explains goes back to the grid. Every wait ends on a deadline.
@MainActor
@Suite("Scroll slide view", .serialized)
struct ScrollSlideViewTests {
    /// Sets the pixel-slide setting for as long as a test's rig lives and puts back what was there.
    private final class SlideSetting {
        private let previous: Any?

        /// `nil` leaves the key absent, as on a fresh install.
        init(_ on: Bool?) {
            previous = UserDefaults.standard.object(forKey: TerminalScrollSlideDriver.defaultsKey)
            if let on {
                UserDefaults.standard.set(on, forKey: TerminalScrollSlideDriver.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: TerminalScrollSlideDriver.defaultsKey)
            }
        }

        deinit {
            if let previous {
                UserDefaults.standard.set(previous, forKey: TerminalScrollSlideDriver.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: TerminalScrollSlideDriver.defaultsKey)
            }
        }
    }

    /// A Host that scrolls a document by the wheel lines it is sent (positive: older, so the top row's number
    /// falls) and, once `repaints` is on, repaints the whole grid 120 ms after each write, with the rows as they
    /// stood at that write.
    @MainActor private final class FakeHost {
        var top = 100
        var rows = 20
        /// Net wheel lines sent, the most older-ward it reached, and every line either way.
        private(set) var signedLines = 0
        private(set) var peakSignedLines = 0
        private(set) var writes = 0
        weak var view: HeelerTerminalView?
        /// The pane the wheel lines go through. Set, each repaint also reaches it as a grid, which is how the pane
        /// learns the lines landed and lets the next one go.
        weak var pane: CmuxPaneAttach?
        private var sequence = 1
        /// Off, the Host only counts what it is sent: the tests that script their own repaints keep them.
        var repaints = false

        func wheel(lines: Int) {
            writes += 1
            signedLines += lines
            peakSignedLines = max(peakSignedLines, signedLines)
            top -= lines
            guard repaints else { return }
            let top = top
            let rows = rows
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                self?.view?.receive(ScrollSlideViewTests.screen(top: top, rows: rows))
                self?.paintPane(top: top, rows: rows)
            }
        }

        func paintPane(top: Int, rows: Int) {
            sequence += 1
            pane?.receive(Self.grid(top: top, rows: rows), sequence: sequence)
        }

        static func grid(top: Int, rows: Int) -> CmuxGrid {
            CmuxGrid(
                surfaceID: "P", columns: 80, rows: rows, activeScreen: .alternate,
                modes: [.init(code: 1000, on: true)],
                rowSpans: (0..<rows).map { .init(row: $0, column: 0, text: "line \(top + $0) of the document") })
        }
    }

    private struct Rig {
        let host: FakeHost
        let setting: SlideSetting
        let window: UIWindow
        let view: HeelerTerminalView
        let session: TerminalAttachSession?
        /// Held so the view's weak reference to it stays live for the whole test.
        let controller: TerminalInputController?
        let rowHeight: CGFloat
    }

    /// `wheel` routes the view's touch scrolling through the pane to the fake Host, as the screens do. Left off, the
    /// pane only counts what its write closure is sent and the view's scroll callback goes nowhere.
    private static func rig(
        cmux: Bool = true, pinned: Bool = false, slide: Bool? = true, wheel: Bool = false
    ) async throws -> Rig {
        let setting = SlideSetting(slide)
        let host = FakeHost()
        let view = TerminalScreenView.makeConfiguredTerminal()
        host.view = view
        var session: TerminalAttachSession?
        var input: TerminalInputController?
        if cmux {
            let pane = CmuxPaneAttach(
                surfaceID: "P",
                write: { input in
                    if case .scroll(let lines, _, _, _) = input { host.wheel(lines: lines) }
                },
                release: {})
            let opened = pane.open()
            let controller = TerminalInputController()
            let generation = controller.beginSession(
                writer: { opened.send($0) }, scroller: wheel ? { opened.scroll($0, rows: $1) } : nil, cmuxPane: pane)
            controller.sessionDidBecomeLive(generation)
            view.inputController = controller
            if wheel {
                host.pane = pane
                pane.receive(FakeHost.grid(top: 100, rows: 30), sequence: 1)
                var output = opened.output.makeAsyncIterator()
                _ = try await output.next()
                view.updateCallbacks(
                    onSizeChanged: nil, onViewportTextChanged: nil, onSend: nil,
                    onScroll: { controller.scroll($0, rows: $1) }, onPaste: nil)
            }
            session = opened
            input = controller
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        controller.view.addSubview(container)
        view.frame = container.bounds
        container.addSubview(view)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        try #require(await eventually { window.layoutIfNeeded(); return view.measuredGrid != nil })
        view.receive(Data("\u{1B}[?1049h\u{1B}[?1000h\u{1B}[?1006h".utf8))
        let rows = min(view.measuredGrid?.rows ?? 20, 30)
        view.receive(screen(top: 100, rows: rows, pinned: pinned))
        try #require(await eventually { view.terminalSession.readViewportText()?.contains("line 102 ") == true })
        // A touch on a screen whose pinned rows are unknown only watches, so the
        // screen first scrolls twice with no finger on it, and the view learns them.
        for top in [101, 100] {
            try await Task.sleep(for: .milliseconds(150))
            view.receive(screen(top: top, rows: rows, pinned: pinned))
        }
        try await Task.sleep(for: .milliseconds(200))
        return Rig(
            host: host, setting: setting, window: window, view: view, session: session, controller: input,
            rowHeight: view.gridPointMapper.cellSize.height)
    }

    /// A header of two rows and an input box of three that a scroll leaves
    /// where they are, when `pinned`. They are painted to the edge of the
    /// screen whatever its width, so a block of that colour spans the full row.
    private static func screen(top: Int, rows: Int, pinned: Bool = false) -> Data {
        var text = ""
        for row in 0..<rows {
            let line: String
            if pinned, row < 2 || row >= rows - 3 { line = "\u{1B}[44mpinned \(row)\u{1B}[K\u{1B}[0m" }
            else { line = "line \(top + row) of the document" }
            text += "\u{1B}[\(row + 1);1H\u{1B}[2K" + line
        }
        return Data(text.utf8)
    }

    /// Reads the surface's frame token and the picture's offset on every display
    /// tick, in the order the main thread sees them.
    @MainActor
    private final class Sampler: NSObject {
        private let view: HeelerTerminalView
        private let sample: () -> Int?
        private(set) var samples: [(token: String?, offset: CGFloat, picture: Int?)] = []
        private var link: CADisplayLink?

        init(_ view: HeelerTerminalView, sample: @escaping () -> Int?) {
            self.view = view
            self.sample = sample
            super.init()
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        @objc private func tick() {
            samples.append((view.presentedFrameToken, view.transform.ty, sample()))
        }

        func stop() {
            link?.invalidate()
            link = nil
        }
    }

    /// A hash of the pixels of one terminal row, drawn on its own so the
    /// sample stays cheap enough not to disturb the display tick it runs in.
    private static func rowHash(_ view: HeelerTerminalView, row: Int) -> Int? {
        let mapper = view.gridPointMapper
        let rect = CGRect(
            x: 0, y: mapper.gridOrigin.y + CGFloat(row) * mapper.cellSize.height,
            width: view.bounds.width, height: mapper.cellSize.height)
        let image = UIGraphicsImageRenderer(bounds: rect).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
        }
        guard let data = image.cgImage?.dataProvider?.data else { return nil }
        return (data as Data).hashValue
    }

    private func strips(_ view: UIView) -> [UIImageView] {
        (view.superview?.subviews ?? []).compactMap { $0 as? UIImageView }
    }

    private static func eventually(
        timeout: Duration = .seconds(5), _ condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(4))
        }
        return condition()
    }

    private func offset(_ view: UIView) -> CGFloat { view.transform.ty }

    @Test func thePictureFollowsAScrollTouchAtOnce() async throws {
        let rig = try await Self.rig()
        defer { rig.window.isHidden = true }
        rig.view.beginSlide()
        rig.view.scrollTouch(translationY: 7)
        #expect(abs(offset(rig.view) - 7) < 0.01)
        rig.view.scrollTouch(translationY: -3)
        #expect(abs(offset(rig.view) - 4) < 0.01)
        await rig.session?.end()
    }

    @Test func aFrameThatMovedRowsTakesThemOffOnceItIsOnScreen() async throws {
        let rig = try await Self.rig()
        defer { rig.window.isHidden = true }
        rig.view.beginSlide()
        let travel = 3 * rig.rowHeight + 4
        rig.view.scrollTouch(translationY: travel)
        #expect(offset(rig.view) > 0 && offset(rig.view) <= travel + 0.01)
        rig.view.receive(Self.screen(top: 97, rows: min(rig.view.measuredGrid?.rows ?? 20, 30)))
        let landed = await Self.eventually(timeout: .seconds(3)) { abs(offset(rig.view) - 4) < 0.5 }
        #expect(landed, "offset after the frame: \(offset(rig.view)), wanted 4")
        await rig.session?.end()
    }

    @Test func aPictureNothingExplainsGoesBackToTheGridAfterTheFingerLeaves() async throws {
        let rig = try await Self.rig()
        defer { rig.window.isHidden = true }
        rig.view.beginSlide()
        rig.view.scrollTouch(translationY: 9)
        rig.view.liftSlide(gliding: false)
        let eased = await Self.eventually(timeout: .seconds(3)) { abs(offset(rig.view)) < 0.01 }
        #expect(eased, "offset left at \(offset(rig.view))")
        await rig.session?.end()
    }

    @Test func aFrameNoShiftCanBeReadFromEasesThePictureToTheGrid() async throws {
        let rig = try await Self.rig()
        defer { rig.window.isHidden = true }
        rig.view.beginSlide()
        rig.view.scrollTouch(translationY: 30)
        rig.view.receive(Self.screen(top: 9_000, rows: min(rig.view.measuredGrid?.rows ?? 20, 30)))
        let eased = await Self.eventually(timeout: .seconds(3)) { abs(offset(rig.view)) < 0.5 }
        #expect(eased, "offset left at \(offset(rig.view))")
        await rig.session?.end()
    }

    @Test func withTheSettingOffAScrollTouchNeverMovesThePicture() async throws {
        let rig = try await Self.rig(slide: false)
        defer { rig.window.isHidden = true }
        rig.view.beginSlide()
        rig.view.scrollTouch(translationY: 7)
        #expect(offset(rig.view) == 0)
        await rig.session?.end()
    }

    /// Build 49 report: a drag showed blank rows below the picture until the Host repainted. With the slide off
    /// (an absent setting, as on a fresh install) a drag of 600 pt older-ward and 300 pt back in one touch leaves the
    /// picture on the grid, and every display frame shows the whole grid's rows: each reads "line N" with N one more
    /// than the row above. The Host here is driven by the wheel lines the pane really wrote, repainting 120 ms after
    /// each, so a broken wheel path leaves the viewport where it was and fails: the top row must move older-ward
    /// after the first leg, and end on the Host's own last top, which is neither the seed nor the first leg's end.
    /// What is sampled is the viewport's text and the view's model and presentation transforms on each display tick,
    /// not composited pixels. Prints `PERF scroll.exposeBlankFrames`; clamping to held rows and prefetching are not
    /// built, since the alternate screen holds no row beyond the one it shows.
    @Test func withTheSettingAbsentADragAndItsReversalNeverShowABlankOrTornFrame() async throws {
        let rig = try await Self.rig(slide: nil, wheel: true)
        defer { rig.window.isHidden = true }
        let view = rig.view
        let host = rig.host
        let gridRows = try #require(view.measuredGrid?.rows, "the terminal measured no grid")
        host.rows = gridRows
        host.paintPane(top: 100, rows: gridRows)
        host.repaints = true
        view.receive(Self.screen(top: 100, rows: gridRows))
        let seeded = await Self.eventually { Self.topRow(view) == 100 && Self.numbers(view, rows: gridRows) != nil }
        try #require(seeded, "the full grid never showed the seed")

        var blankFrames = 0
        var tornFrames = 0
        var movedFrames = 0
        var frames = 0
        let sampler = Sampler(view) {
            frames += 1
            let presented = view.layer.presentation()?.transform.m42 ?? 0
            if abs(view.transform.ty) > 0.01 || abs(presented) > 0.01 { movedFrames += 1 }
            guard let numbers = Self.numbers(view, rows: gridRows) else {
                blankFrames += 1
                return nil
            }
            if !zip(numbers, numbers.dropFirst()).allSatisfy({ $1 == $0 + 1 }) { tornFrames += 1 }
            return nil
        }
        defer { sampler.stop() }
        view.beginSlide()
        let steps = 25
        let perStep = 600.0 / Double(steps)
        for _ in 1...steps {
            view.scrollTouch(translationY: CGFloat(perStep))
            try await Task.sleep(for: .milliseconds(16))
        }
        await Self.waitForQuiet(host)
        let outwardTop = host.top
        let movedOlder = await Self.eventually(timeout: .seconds(3)) { Self.topRow(view) == outwardTop }
        let firstLegEnd = Self.topRow(view)
        // Reverse 4 rows (~1 wheel line at notchesPerLine=3) so net wheel lines stays strictly between 0 and peak.
        for _ in 0..<4 {
            view.scrollTouch(translationY: -rig.rowHeight)
            try await Task.sleep(for: .milliseconds(16))
        }
        view.liftSlide(gliding: false)
        await Self.waitForQuiet(host)
        let finalTop = host.top
        let settled = await Self.eventually(timeout: .seconds(3)) { Self.topRow(view) == finalTop }
        try await Task.sleep(for: .milliseconds(200))
        sampler.stop()
        print("PERF scroll.exposeBlankFrames=\(blankFrames) tornFrames=\(tornFrames) offsetMovedFrames=\(movedFrames) frames=\(frames) gridRows=\(gridRows) hostWrites=\(host.writes) peakWheelLines=\(host.peakSignedLines) netWheelLines=\(host.signedLines) topSeed=100 topAfterFirstLeg=\(firstLegEnd.map(String.init) ?? "none") topFinal=\(finalTop) (slide setting absent -> default ON; sampled viewport text and model plus presentation transform per display tick)")
        #expect(TerminalScrollSlideDriver.isEnabled())
        #expect(frames > 60, "the display link ticked \(frames) times")
        #expect(movedFrames > 0, "the picture stayed static when pixel scrolling defaults to ON")
        #expect(blankFrames == 0, "\(blankFrames) frames showed a blank or unmarked row among \(gridRows)")
        #expect(tornFrames == 0, "\(tornFrames) frames showed rows out of order")
        #expect(host.writes > 0 && host.peakSignedLines > 0, "no older-ward wheel line reached the Host")
        #expect(movedOlder && outwardTop < 100, "the first leg never moved the viewport older-ward: host top \(outwardTop)")
        #expect(host.signedLines > 0 && host.signedLines < host.peakSignedLines, "the reversal did not reach the Host as newer-ward lines")
        #expect(settled && finalTop != 100 && finalTop != outwardTop, "the viewport never reached the Host's last top \(finalTop)")
        await rig.session?.end()
    }

    /// Waits until the Host has been sent no wheel line for half a second, so what it holds is where the gesture left it.
    private static func waitForQuiet(_ host: FakeHost) async {
        var seen = host.writes
        var quietSince = ContinuousClock.now
        let deadline = ContinuousClock.now + .seconds(6)
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            if host.writes != seen {
                seen = host.writes
                quietSince = ContinuousClock.now
            } else if ContinuousClock.now - quietSince >= .milliseconds(500) {
                return
            }
        }
    }

    /// The top row's number, or nil when it is not a "line N" row.
    private static func topRow(_ view: HeelerTerminalView) -> Int? {
        let first = (view.terminalSession.readViewportText() ?? "").split(separator: "\n", omittingEmptySubsequences: false).first
        return first.flatMap { lineNumber(String($0)) }
    }

    /// The numbers of the grid's `rows` rows, or nil when any is blank, not a "line N" row, or missing.
    private static func numbers(_ view: HeelerTerminalView, rows: Int) -> [Int]? {
        let shown = (view.terminalSession.readViewportText() ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        guard shown.count >= rows else { return nil }
        let numbers = shown.prefix(rows).compactMap { lineNumber(String($0)) }
        return numbers.count == rows ? numbers : nil
    }

    /// The N of a "line N of the document" row, or nil for a blank or other row.
    private static func lineNumber(_ row: String) -> Int? {
        let parts = row.split(separator: " ")
        guard parts.count >= 2, parts[0] == "line" else { return nil }
        return Int(parts[1])
    }

    @Test func aTerminalNotOnACmuxPaneDoesNotSlide() async throws {
        let rig = try await Self.rig(cmux: false)
        defer { rig.window.isHidden = true }
        rig.view.beginSlide()
        rig.view.scrollTouch(translationY: 7)
        #expect(offset(rig.view) == 0)
    }

    @Test func pinnedRowsStayWhereTheyAreWhileTheRestSlides() async throws {
        let rig = try await Self.rig(pinned: true)
        defer { rig.window.isHidden = true }
        let rows = min(rig.view.measuredGrid?.rows ?? 20, 30)
        rig.view.beginSlide()
        let atBegin = await Self.eventually(timeout: .seconds(3)) { strips(rig.view).count == 2 }
        #expect(atBegin, "strips at the first touch: \(strips(rig.view).count)")
        rig.view.scrollTouch(translationY: 3 * rig.rowHeight + 4)
        rig.view.receive(Self.screen(top: 97, rows: rows, pinned: true))
        let landed = await Self.eventually(timeout: .seconds(3)) { abs(offset(rig.view) - 4) < 0.5 }
        #expect(landed, "offset \(offset(rig.view)), wanted 4 once the frame landed")
        #expect(strips(rig.view).count == 2)
        let home = CGPoint(x: rig.view.center.x - rig.view.bounds.width / 2, y: rig.view.center.y - rig.view.bounds.height / 2)
        let found = strips(rig.view).sorted { $0.frame.minY < $1.frame.minY }
        if found.count == 2 {
            #expect(found[0].frame.minY == home.y)
            #expect(abs(found[1].frame.maxY - (home.y + rig.view.bounds.height)) < 0.01)
            #expect(found[0].frame.maxY < found[1].frame.minY)
        }
        rig.view.liftSlide(gliding: false)
        let gone = await Self.eventually(timeout: .seconds(3)) { strips(rig.view).isEmpty && abs(offset(rig.view)) < 0.01 }
        #expect(gone, "strips \(strips(rig.view).count), offset \(offset(rig.view))")
        await rig.session?.end()
    }

    @Test func aSlideEndsWhenTheScreenStopsTakingTheWheel() async throws {
        let rig = try await Self.rig()
        defer { rig.window.isHidden = true }
        rig.view.beginSlide()
        rig.view.scrollTouch(translationY: 12)
        rig.view.receive(Data("\u{1B}[?1000l".utf8))
        let ended = await Self.eventually(timeout: .seconds(3)) { abs(offset(rig.view)) < 0.01 }
        #expect(ended, "offset left at \(offset(rig.view))")
        await rig.session?.end()
    }

    /// The swap the slide makes when a frame lands: the new pixels reach the
    /// screen one display frame after the frame token changes (gate G2px), so
    /// the smaller offset is shown that frame, not the one the token changed in,
    /// or the picture shows the content twice moved. Prints `SCROLLGATE G2swap`.
    @Test func theOffsetChangesOneDisplayFrameAfterTheFrameToken() async throws {
        try await swapGate(label: "G2swap", pinned: false, reversed: false)
    }

    /// The same swap after a reversed drag on a pinned screen, where the band
    /// mask has moved: the baseline must not be the old mask's pixels.
    @Test func theOffsetStillChangesOnThePixelTickAfterAReversedPinnedDrag() async throws {
        try await swapGate(label: "G2swapReversed", pinned: true, reversed: true)
    }

    private func swapGate(label: String, pinned: Bool, reversed: Bool) async throws {
        let rig = try await Self.rig(pinned: pinned)
        defer { rig.window.isHidden = true }
        let rows = min(rig.view.measuredGrid?.rows ?? 20, 30)
        rig.view.receive(Data("\u{1B}[?25l".utf8))
        rig.view.beginSlide()
        rig.view.scrollTouch(translationY: rig.rowHeight)
        if reversed {
            try await Task.sleep(for: .milliseconds(100))
            rig.view.scrollTouch(translationY: -2 * rig.rowHeight)
        }
        let top = reversed ? 101 : 99
        try await Task.sleep(for: .milliseconds(200))
        let startOffset = rig.view.transform.ty
        #expect(abs(startOffset) > 0.5)
        let bodyRow = 5
        let sampler = Sampler(rig.view) { Self.rowHash(rig.view, row: bodyRow) }
        defer { sampler.stop() }
        try await Task.sleep(for: .milliseconds(50))
        let sentAt = sampler.samples.count
        rig.view.receive(Self.screen(top: top, rows: rows, pinned: pinned))
        let swapped = await Self.eventually(timeout: .seconds(3)) { abs(offset(rig.view)) < 0.5 }
        try await Task.sleep(for: .milliseconds(100))
        sampler.stop()
        let samples = sampler.samples
        guard sentAt >= 1, samples.count > sentAt, let last = samples.last else {
            Issue.record("\(label): the display link gave \(samples.count) samples, \(sentAt) before the send, so nothing was measured")
            await rig.session?.end()
            return
        }
        let after = samples.enumerated().filter { $0.offset >= sentAt }
        let before = samples[sentAt - 1]
        let settled = last.picture
        let validPixels = before.picture != nil && settled != nil && before.picture != settled
        let frameAt = after.first { $0.element.token != before.token }.map { $0.offset - sentAt }
        let pixelsAt = validPixels ? after.first { $0.element.picture == settled }.map { $0.offset - sentAt } : nil
        let offsetAt = after.first { abs($0.element.offset - startOffset) > 0.5 }.map { $0.offset - sentAt }
        let gap = frameAt.flatMap { frame in offsetAt.map { $0 - frame } }
        let agreement = pixelsAt.flatMap { pixel in offsetAt.map { $0 - pixel } }
        let scrolled = rig.view.terminalSession.readViewportText()?.contains("line \(top + bodyRow) ") == true
        let same = swapped && scrolled && validPixels && (agreement == 0)
            && (gap.map { (0...2).contains($0) } ?? false)
        let detail = "swapped=\(swapped) scrolled=\(scrolled) validPixels=\(validPixels) samples=\(samples.count) frameChangedAtTick=\(frameAt.map(String.init) ?? "never") pixelsChangedAtTick=\(pixelsAt.map(String.init) ?? "never") offsetChangedAtTick=\(offsetAt.map(String.init) ?? "never") gapTicks=\(gap.map(String.init) ?? "none") offsetMinusPixelsTicks=\(agreement.map(String.init) ?? "none") (body row \(bodyRow) hashed alone each tick; pixelsChangedAtTick is the first tick the row equals its settled picture, which must differ from the picture before the send; the offset must change on that same tick: +1 is the late compensation, -1 is early, and either fails)"
        print("SCROLLGATE \(label) \(same ? "PASS" : "FAIL") \(detail)")
        #expect(same, "\(detail)")
        await rig.session?.end()
    }

    /// The slide hashes one row of pixels on each display tick while a frame is
    /// pending, on the main thread. Prints `SCROLLGATE rowHash` with the cost.
    @Test func samplingOneRowOfPixelsIsCheapEnoughForADisplayTick() async throws {
        let rig = try await Self.rig()
        defer { rig.window.isHidden = true }
        var hashes = 0
        var costs: [Double] = []
        let runs = 60
        for _ in 0..<runs {
            let start = ContinuousClock.now
            if rig.view.rowPixelHash(5) != nil { hashes += 1 }
            let elapsed = ContinuousClock.now - start
            costs.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
        }
        let sorted = costs.sorted()
        let each = costs.reduce(0, +) / Double(runs)
        let p95 = sorted[Int(Double(runs) * 0.95)]
        let worst = sorted[runs - 1]
        let passed = hashes == runs && each < 4 && p95 < 8
        print("SCROLLGATE rowHash \(passed ? "PASS" : "FAIL") valid=\(hashes)/\(runs) msMean=\(each) msP95=\(p95) msMax=\(worst) (budget mean 4 ms and p95 8 ms of a 16.7 ms tick)")
        #expect(passed, "valid \(hashes)/\(runs), mean \(each) ms, p95 \(p95) ms, max \(worst) ms")
        await rig.session?.end()
    }

    /// The pixel read draws a row at one pixel per point, so the hash has to
    /// still differ when one glyph of the row does: a letter case, a digit and a
    /// comma for a full stop. Prints `SCROLLGATE rowHashSensitivity`.
    @Test func aSingleGlyphChangedInARowChangesItsPixelHash() async throws {
        let rig = try await Self.rig(cmux: false)
        defer { rig.window.isHidden = true }
        let view = rig.view
        view.receive(Data("\u{1B}[?25l".utf8))
        struct Read {
            let hash: Int?
            let textShown: Bool
        }
        func write(_ text: String) async throws -> Read {
            view.receive(Data("\u{1B}[6;1H\u{1B}[2K\(text)".utf8))
            let shown = await Self.eventually { view.terminalSession.readViewportText()?.contains(text) == true }
            try await Task.sleep(for: .milliseconds(150))
            return Read(hash: view.rowPixelHash(5), textShown: shown)
        }
        let original = "report: total 4,200 units."
        let base = try await write(original)
        let again = try await write(original)
        let variants = [
            "case": "report: Total 4,200 units.",
            "digit": "report: total 4,260 units.",
            "punctuation": "report: total 4,200 units,",
        ]
        var problems: [String] = []
        for (name, text) in variants.sorted(by: { $0.key < $1.key }) {
            let changed = try await write(text)
            let restored = try await write(original)
            let distinct = changed.textShown && changed.hash != nil && changed.hash != base.hash
            let back = restored.textShown && restored.hash == base.hash
            if !distinct || !back {
                problems.append("\(name)(shown=\(changed.textShown) differs=\(changed.hash != base.hash) restoredShown=\(restored.textShown) restoredEqualsBase=\(restored.hash == base.hash))")
            }
        }
        let ready = base.textShown && base.hash != nil && again.textShown && base.hash == again.hash
        let passed = ready && problems.isEmpty
        print("SCROLLGATE rowHashSensitivity \(passed ? "PASS" : "FAIL") baseReadable=\(ready) problems=\(problems)")
        #expect(passed, "base readable and repeatable \(ready), problems \(problems)")
        await rig.session?.end()
    }

    /// A pinned drag with frames landing, as the finger moves: what each display
    /// tick of the slide costs on the main thread, all the work a tick does (two
    /// idle row hashes, the commit's rehash and repin included). Prints
    /// `SCROLLGATE tickCost`.
    @Test func aPinnedDragKeepsEveryDisplayTickWithinTheFrameBudget() async throws {
        let rig = try await Self.rig(pinned: true)
        defer { rig.window.isHidden = true }
        let rows = min(rig.view.measuredGrid?.rows ?? 20, 30)
        rig.view.beginSlide()
        var top = 100
        for step in 0..<90 {
            rig.view.scrollTouch(translationY: 3)
            if step % 15 == 14 {
                top -= 1
                rig.view.receive(Self.screen(top: top, rows: rows, pinned: true))
            }
            try await Task.sleep(for: .milliseconds(17))
        }
        let costs = rig.view.slideTickMilliseconds
        let compensations = rig.view.slideCompensations
        let profile = rig.view.slideProfile.sorted { $0.value.milliseconds > $1.value.milliseconds }
            .map { "\($0.key) \(String(format: "%.2f", $0.value.milliseconds / Double(costs.count)))ms/tick x\($0.value.calls)" }
            .joined(separator: ", ")
        let pinnedStrips = strips(rig.view).count
        rig.view.liftSlide(gliding: false)
        guard costs.count >= 60, compensations >= 4, pinnedStrips == 2 else {
            Issue.record("not the load the gate needs: \(costs.count) ticks (60 wanted), \(compensations) compensations (4 wanted of 6 frames), \(pinnedStrips) pinned strips (2 wanted)")
            await rig.session?.end()
            return
        }
        let sorted = costs.sorted()
        let mean = costs.reduce(0, +) / Double(costs.count)
        let p95 = sorted[Int(Double(costs.count) * 0.95)]
        let worst = sorted[costs.count - 1]
        let passed = mean < 4 && p95 < 8 && worst < 16
        print("SCROLLGATE tickCost \(passed ? "PASS" : "FAIL") ticks=\(costs.count) msMean=\(mean) msP95=\(p95) msMax=\(worst) compensations=\(compensations) pinnedStrips=\(pinnedStrips) profile=[\(profile)] (budget mean 4, p95 8, max 16 of a 16.7 ms tick, pinned drag, 6 frames landing)")
        #expect(passed, "ticks \(costs.count), mean \(mean) ms, p95 \(p95) ms, max \(worst) ms")
        await rig.session?.end()
    }

    /// With the header and the input box pinned, the picture's own copies of
    /// them do not show in the body: the mask is the picture's own body that
    /// lands inside the band. At a positive offset d the top d points of the
    /// band have no picture (background), so the mask meets the bottom strip but
    /// starts d below the top one; at a negative offset it is the other way.
    @Test func theSlidingPictureIsMaskedToItsOwnBodyInsideTheBand() async throws {
        let rig = try await Self.rig(pinned: true)
        defer { rig.window.isHidden = true }
        rig.view.beginSlide()
        let pinned = await Self.eventually(timeout: .seconds(3)) { strips(rig.view).count == 2 }
        #expect(pinned)
        let found = strips(rig.view).sorted { $0.frame.minY < $1.frame.minY }
        guard found.count == 2 else { return }
        let h = found[0].frame.maxY, b = found[1].frame.minY
        let d = rig.rowHeight * 0.5
        rig.view.scrollTouch(translationY: d)
        var mask = try #require(rig.view.layer.mask)
        var band = rig.view.convert(mask.frame, to: rig.view.superview)
        #expect(abs(band.minY - (h + d)) < 0.5, "offset +d: mask top \(band.minY), wanted \(h + d)")
        #expect(abs(band.maxY - b) < 0.5, "offset +d: mask bottom \(band.maxY), wanted \(b)")
        rig.view.scrollTouch(translationY: -2 * d)
        mask = try #require(rig.view.layer.mask)
        band = rig.view.convert(mask.frame, to: rig.view.superview)
        #expect(abs(band.minY - h) < 0.5, "offset -d: mask top \(band.minY), wanted \(h)")
        #expect(abs(band.maxY - (b - d)) < 0.5, "offset -d: mask bottom \(band.maxY), wanted \(b - d)")
        await rig.session?.end()
    }

    /// The share of one pixel row of `image`, `y` points down, that has `color`.
    private func share(of color: [UInt8], at y: CGFloat, in image: UIImage) -> Double {
        guard let cg = image.cgImage else { return 0 }
        let width = cg.width, height = cg.height
        let row = min(max(Int(y * image.scale), 0), height - 1)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drew = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return 0 }
        var same = 0
        for x in 0..<width {
            let at = (row * width + x) * 4
            if abs(Int(bytes[at]) - Int(color[0])) < 12, abs(Int(bytes[at + 1]) - Int(color[1])) < 12,
                abs(Int(bytes[at + 2]) - Int(color[2])) < 12 { same += 1 }
        }
        return Double(same) / Double(width)
    }

    private func pixel(of image: UIImage, atY y: CGFloat) -> [UInt8] {
        guard let cg = image.cgImage else { return [0, 0, 0] }
        var bytes = [UInt8](repeating: 0, count: 4)
        let crop = CGRect(x: cg.width / 2, y: Int(y * image.scale), width: 1, height: 1)
        guard let one = cg.cropping(to: crop) else { return [0, 0, 0] }
        bytes.withUnsafeMutableBytes { raw in
            CGContext(
                data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                .draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return Array(bytes.prefix(3))
    }

    /// Pixels, not frames: header and input box are full-width blocks, the body
    /// is text. At an offset either way, no row of the strip where the picture's
    /// copy of a pinned row would have slid may be that block colour. Two
    /// controls make the check mean something: the block is seen in the strip
    /// at rest, and with the first, wrong, mask (which began at h-d) the leak is seen.
    @Test func noPinnedPixelsShowInTheBodyAtEitherOffset() async throws {
        let rig = try await Self.rig(pinned: true)
        defer { rig.window.isHidden = true }
        rig.view.beginSlide()
        let pinnedNow = await Self.eventually(timeout: .seconds(3)) { strips(rig.view).count == 2 }
        #expect(pinnedNow)
        let found = strips(rig.view).sorted { $0.frame.minY < $1.frame.minY }
        guard found.count == 2, let container = rig.view.superview else { return }
        let headerBottom = found[0].frame.maxY
        let footerTop = found[1].frame.minY
        let render = UIGraphicsImageRenderer(bounds: container.bounds)
        func shot() -> UIImage { render.image { _ in container.drawHierarchy(in: container.bounds, afterScreenUpdates: false) } }
        func leak(_ image: UIImage, _ block: [UInt8], from: CGFloat, to: CGFloat) -> Double {
            stride(from: from, to: to, by: 2).map { share(of: block, at: $0, in: image) }.max() ?? 0
        }

        let still = shot()
        let block = pixel(of: still, atY: headerBottom / 2)
        #expect(share(of: block, at: headerBottom / 2, in: still) > 0.9, "control: the header block is not on screen at rest")
        let d = rig.rowHeight * 0.5
        rig.view.scrollTouch(translationY: d)
        try await Task.sleep(for: .milliseconds(150))
        let down = shot()
        #expect(leak(down, block, from: headerBottom + 2, to: headerBottom + d - 2) < 0.5, "block colour in the body below the header at +d")
        #expect(down.pngData() != still.pngData(), "control: the body did not move")

        let band = try #require(rig.view.layer.mask)
        let correct = band.frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.frame = CGRect(x: 0, y: headerBottom - d, width: correct.width, height: correct.height + d)
        CATransaction.commit()
        try await Task.sleep(for: .milliseconds(150))
        let wrong = shot()
        #expect(leak(wrong, block, from: headerBottom + 2, to: headerBottom + d - 2) >= 0.5, "control: the first mask's leak is not seen, so the check cannot fail")

        rig.view.scrollTouch(translationY: 0.001)
        rig.view.scrollTouch(translationY: -2 * d)
        try await Task.sleep(for: .milliseconds(150))
        let up = shot()
        #expect(leak(up, block, from: footerTop - d + 2, to: footerTop - 2) < 0.5, "block colour in the body above the input box at -d")
        await rig.session?.end()
    }

    @Test func compositedSmoothScrollTracksSubRowAndBufferedReverseOneToOneZeroBlankGap() async throws {
        let rowHeight: CGFloat = 20
        let rows = 15
        let bounds = CGRect(x: 0, y: 0, width: 320, height: CGFloat(rows) * rowHeight)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }

        let controller = UIViewController()
        let container = UIView(frame: bounds)
        container.backgroundColor = .black
        container.clipsToBounds = true
        let contentView = UIView(frame: bounds)
        contentView.backgroundColor = UIColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1)
        container.addSubview(contentView)
        controller.view.addSubview(container)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()

        var topLine = 100
        func paintStripes(top: Int) {
            contentView.subviews.forEach { $0.removeFromSuperview() }
            for row in 0..<rows {
                let stripe = UIView(frame: CGRect(x: 0, y: CGFloat(row) * rowHeight, width: bounds.width, height: rowHeight))
                let line = top + row
                stripe.backgroundColor = (line % 2 == 0)
                    ? UIColor(red: 0.25, green: 0.45, blue: 0.78, alpha: 1)
                    : UIColor(red: 0.18, green: 0.30, blue: 0.52, alpha: 1)
                let label = UILabel(frame: stripe.bounds.insetBy(dx: 8, dy: 0))
                label.text = "line \(line) of the document"
                label.textColor = .white
                stripe.addSubview(label)
                contentView.addSubview(stripe)
            }
            contentView.layoutIfNeeded()
        }
        paintStripes(top: topLine)

        func snapshot() -> UIImage? {
            UIGraphicsImageRenderer(bounds: bounds).image { _ in
                contentView.drawHierarchy(in: bounds, afterScreenUpdates: true)
            }
        }

        let composite = TerminalScrollCompositeHost()
        var frameSeq = 0
        var presentedY: CGFloat = 0
        let surface = TerminalScrollSlideDriver.Surface(
            rowTexts: { (0..<rows).map { "line \(topLine + $0) of the document" } },
            frameToken: { "f-\(frameSeq)" },
            rowHeight: { rowHeight },
            rows: { rows },
            presentedOffset: { presentedY },
            show: { offset, _ in
                presentedY = offset
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                contentView.transform = CGAffineTransform(translationX: 0, y: offset)
                composite.layout(
                    in: container,
                    relativeTo: contentView,
                    offset: offset,
                    bodyTop: 0,
                    bodyBottom: bounds.height)
                CATransaction.commit()
            },
            isEligible: { true },
            pin: { _ in true },
            rowPixels: { _ in nil },
            outputIsFresh: { true },
            clampOffset: { virtualOffset, rHeight in
                composite.compositedOffset(forVirtualOffset: virtualOffset, rowHeight: rHeight)
            },
            onSlideDidBegin: {
                composite.captureBaselineIfNeeded(
                    bodyTop: 0,
                    bodyBottom: bounds.height,
                    rowHeight: rowHeight,
                    geometryKey: "320x300",
                    snapshot: snapshot)
            },
            onCommitShift: { shift, rHeight, _ in
                composite.didCommitShift(
                    rows: shift,
                    rowHeight: rHeight,
                    bodyTop: 0,
                    bodyBottom: bounds.height,
                    geometryKey: "320x300",
                    snapshot: snapshot)
            },
            onInvalidateComposite: {
                composite.purge(removeContainer: false)
            })

        let driver = TerminalScrollSlideDriver(surface: surface, bandsKnown: true)
        driver.begin(at: .milliseconds(0))

        // 1. Sub-row 7 pt drag tracks 1:1; large unseen drag rubber-bands <= 0.85 * rowHeight (17 pt).
        driver.drag(by: 7, at: .milliseconds(8))
        #expect(abs(presentedY - 7) < 0.01)
        driver.drag(by: 93, at: .milliseconds(16))
        #expect(presentedY > 11 && presentedY <= 0.85 * rowHeight + 0.01)

        // 2. Host shifts older by 3 rows (60 pt): departing bottom 3 rows stitch into belowStrips,
        // remaining offset rebases cleanly by exact 3 * rowHeight (100 - 60 = 40 -> capped rubber-band).
        topLine -= 3
        paintStripes(top: topLine)
        driver.tick(at: .milliseconds(24))
        frameSeq += 1
        driver.tick(at: .milliseconds(32))
        driver.tick(at: .milliseconds(40))
        #expect(abs(driver.offset - 40) < 0.01)
        #expect(abs(composite.buffer.belowHeightPoints - 60) < 0.01)

        // Consume remaining +40 pt with 2 more older rows so offset hits 0 and belowStrips holds 100 pt.
        topLine -= 2
        paintStripes(top: topLine)
        driver.tick(at: .milliseconds(48))
        frameSeq += 1
        driver.tick(at: .milliseconds(56))
        driver.tick(at: .milliseconds(64))
        #expect(abs(driver.offset) < 0.01)
        #expect(abs(composite.buffer.belowHeightPoints - 100) < 0.01)

        // 3. Reverse drag (-50 pt) into buffered belowStrips: strict 1:1 tracking (-50.0 exact)
        // and rendered composite fills both below-edge strips [250..<300] with zero black void!
        driver.drag(by: -50, at: .milliseconds(72))
        #expect(abs(presentedY + 50) < 0.01)

        let rendered = UIGraphicsImageRenderer(bounds: bounds).image { _ in
            container.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        let strip0Black = share(of: [0, 0, 0], at: bounds.height - 25, in: rendered)
        let strip1Black = share(of: [0, 0, 0], at: bounds.height - 5, in: rendered)
        #expect(strip0Black < 0.1, "expected composited strip 0 to fill bottom edge without black gap, got \(strip0Black)")
        #expect(strip1Black < 0.1, "expected composited strip 1 to fill bottom edge without black gap, got \(strip1Black)")
    }

    @Test func compositedEdgeBufferCapsAtTwoViewportsAndThreeMegabytesAndPurges() throws {
        var buffer = TerminalScrollEdgeBuffer(viewportBodyHeight: 200)
        let rowHeight: CGFloat = 20

        // Push 10 strips of 5 rows (100 pt each -> 1,000 pt total attempted) > 2 * 200 = 400 pt cap.
        for _ in 0..<10 {
            let strip = TerminalScrollEdgeStrip(
                rowCount: 5,
                heightPoints: 100,
                byteCount: 256 * 1024,
                image: nil)
            buffer.pushDepartingStrip(strip, to: .below, rowHeight: rowHeight)
            #expect(buffer.totalHeightPoints <= 400 + 0.01)
            #expect(buffer.totalBytes <= TerminalScrollEdgeBuffer.defaultMaxBytes)
        }

        // Verify byte cap (<= 3 MB) enforces eviction even when height cap is spacious.
        var byteBounded = TerminalScrollEdgeBuffer(viewportBodyHeight: 10_000)
        for _ in 0..<5 {
            let strip = TerminalScrollEdgeStrip(
                rowCount: 10,
                heightPoints: 200,
                byteCount: 1_024 * 1024,
                image: nil)
            byteBounded.pushDepartingStrip(strip, to: .below, rowHeight: rowHeight)
            #expect(byteBounded.totalBytes <= TerminalScrollEdgeBuffer.defaultMaxBytes)
        }
        #expect(byteBounded.belowStrips.count == 3)

        // Verify purge on resize geometry change and simulated memory warning.
        let host = TerminalScrollCompositeHost()
        let img = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 100)).image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 100))
        }
        host.captureBaselineIfNeeded(bodyTop: 0, bodyBottom: 100, rowHeight: 20, geometryKey: "40x100") { img }
        host.didCommitShift(rows: 2, rowHeight: 20, bodyTop: 0, bodyBottom: 100, geometryKey: "40x100") { img }
        #expect(host.buffer.belowHeightPoints == 40)

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(host.buffer.totalBytes == 0 && host.buffer.totalHeightPoints == 0)

        host.captureBaselineIfNeeded(bodyTop: 0, bodyBottom: 100, rowHeight: 20, geometryKey: "40x100") { img }
        host.didCommitShift(rows: 2, rowHeight: 20, bodyTop: 0, bodyBottom: 100, geometryKey: "40x100") { img }
        #expect(host.buffer.belowHeightPoints == 40)
        host.invalidateIfGeometryChanged("80x100", bodyTop: 0, bodyBottom: 100, rowHeight: 20)
        #expect(host.buffer.totalBytes == 0 && host.buffer.totalHeightPoints == 0)
    }

    @Test func momentumUsesPoint994FrictionAndHaltsCleanlyWithZeroTrailingRows() async throws {
        #expect(abs(TerminalTouchMomentum.retention - 0.994) < 1e-6)
        var acc = TerminalTouchScrollAccumulator()
        // Scroll downward slightly (15 pt of 20 pt row) then reverse sharply: remainder resets so 0 old rows emit.
        #expect(acc.rows(for: 15, pointsPerRow: 20) == 0)
        #expect(acc.rows(for: -5, pointsPerRow: 20) == 0)
        #expect(acc.remainder == -5)

        let rig = try await Self.rig(wheel: true)
        defer { rig.window.isHidden = true }
        rig.host.repaints = true
        rig.view.startTouchScrollMomentum(velocityY: 2_400)
        #expect(rig.view.isTouchScrollMomentumRunning)
        #expect(rig.view.tapAction(at: CGPoint(x: 10, y: 10)) == .haltMomentum)

        // Halting momentum (touch-down / reliable input) stops glide immediately and emits 0 trailing rows.
        rig.view.noteReliableInputBegan()
        let writesAtHalt = rig.host.writes
        try await Task.sleep(for: .milliseconds(120))
        #expect(!rig.view.isTouchScrollMomentumRunning)
        #expect(rig.host.writes == writesAtHalt)
        await rig.session?.end()
    }

    @Test func compositedEaseBackKeepsStripsVisibleDuringAnimationAndPreservesBaselineAcrossBandDiscovery() {
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
        let superview = UIView(frame: bounds)
        let terminalView = UIView(frame: bounds)
        superview.addSubview(terminalView)

        let host = TerminalScrollCompositeHost()
        let img = UIGraphicsImageRenderer(size: bounds.size).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(bounds)
        }
        // Baseline captured before pinned bands are known (full height 0..<200), using viewport-only geometryKey.
        let viewportKey = "320x200|80x10|2000"
        host.captureBaselineIfNeeded(bodyTop: 0, bodyBottom: 200, rowHeight: 20, geometryKey: viewportKey) { img }
        // First shift discovers pinned bands (bodyTop=40, bodyBottom=140); baselineSnapshot must NOT self-purge!
        host.didCommitShift(rows: 2, rowHeight: 20, bodyTop: 40, bodyBottom: 140, geometryKey: viewportKey) { img }
        #expect(host.buffer.belowHeightPoints == 40)

        // Position strip at -30 pt inside [40..<140].
        host.layout(in: superview, relativeTo: terminalView, offset: -30, bodyTop: 40, bodyBottom: 140)
        #expect(!host.isContainerHiddenForTesting)
        #expect(host.visibleBelowStripFramesForTesting.first?.minY == 70)

        // Ease-back to offset=0 with animated=true keeps container visible and moves strip flush outside bottom (minY == 100).
        host.layout(in: superview, relativeTo: terminalView, offset: 0, bodyTop: 40, bodyBottom: 140, animated: true)
        #expect(!host.isContainerHiddenForTesting)
        #expect(host.visibleBelowStripFramesForTesting.first?.minY == 100)

        // Non-animated completion at offset=0 hides container cleanly.
        host.layout(in: superview, relativeTo: terminalView, offset: 0, bodyTop: 40, bodyBottom: 140, animated: false)
        #expect(host.isContainerHiddenForTesting)
    }
}
