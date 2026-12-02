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
    private struct Rig {
        let window: UIWindow
        let view: HeelerTerminalView
        let session: TerminalAttachSession?
        /// Held so the view's weak reference to it stays live for the whole test.
        let controller: TerminalInputController?
        let rowHeight: CGFloat
    }

    private static func rig(cmux: Bool = true, pinned: Bool = false) async throws -> Rig {
        let view = TerminalScreenView.makeConfiguredTerminal()
        var session: TerminalAttachSession?
        var input: TerminalInputController?
        if cmux {
            let pane = CmuxPaneAttach(surfaceID: "P", write: { _ in }, release: {})
            let opened = pane.open()
            let controller = TerminalInputController()
            let generation = controller.beginSession(writer: { opened.send($0) }, cmuxPane: pane)
            controller.sessionDidBecomeLive(generation)
            view.inputController = controller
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
        return Rig(
            window: window, view: view, session: session, controller: input,
            rowHeight: view.gridPointMapper.cellSize.height)
    }

    /// A header of two rows and an input box of three that a scroll leaves
    /// where they are, when `pinned`.
    private static func screen(top: Int, rows: Int, pinned: Bool = false) -> Data {
        var text = ""
        for row in 0..<rows {
            let line: String
            if pinned, row < 2 { line = "header \(row)" }
            else if pinned, row >= rows - 3 { line = "input \(row)" }
            else { line = "line \(top + row) of the document" }
            text += "\u{1B}[\(row + 1);1H\u{1B}[2K" + line
        }
        return Data(text.utf8)
    }

    /// Reads the surface's frame token and the picture's offset on every display
    /// tick, in the order the main thread sees them.
    private final class Sampler: NSObject {
        private let view: HeelerTerminalView
        private(set) var samples: [(token: String?, offset: CGFloat)] = []
        private var link: CADisplayLink?

        init(_ view: HeelerTerminalView) {
            self.view = view
            super.init()
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        @objc private func tick() {
            samples.append((view.presentedFrameToken, view.transform.ty))
        }

        func stop() {
            link?.invalidate()
            link = nil
        }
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
        #expect(abs(offset(rig.view) - travel) < 0.01)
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
        rig.view.scrollTouch(translationY: 3 * rig.rowHeight + 4)
        rig.view.receive(Self.screen(top: 97, rows: rows, pinned: true))
        let pinned = await Self.eventually(timeout: .seconds(3)) { strips(rig.view).count == 2 && abs(offset(rig.view) - 4) < 0.5 }
        #expect(pinned, "strips \(strips(rig.view).count), offset \(offset(rig.view))")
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

    /// The swap the slide makes when a frame lands: new frame and smaller offset
    /// in the same display tick, or the picture shows the content twice moved.
    /// Prints `SCROLLGATE G2swap`.
    @Test func theSwapChangesTheFrameAndTheOffsetInTheSameTick() async throws {
        let rig = try await Self.rig()
        defer { rig.window.isHidden = true }
        let rows = min(rig.view.measuredGrid?.rows ?? 20, 30)
        rig.view.beginSlide()
        rig.view.scrollTouch(translationY: rig.rowHeight)
        let sampler = Sampler(rig.view)
        defer { sampler.stop() }
        try await Task.sleep(for: .milliseconds(100))
        rig.view.receive(Self.screen(top: 99, rows: rows))
        let swapped = await Self.eventually(timeout: .seconds(3)) { abs(offset(rig.view)) < 0.5 }
        try await Task.sleep(for: .milliseconds(100))
        sampler.stop()
        let samples = sampler.samples
        let first = samples.first?.token
        let frameAt = samples.firstIndex { $0.token != first }
        let offsetAt = samples.firstIndex { abs($0.offset - rig.rowHeight) > 0.5 }
        let same = frameAt != nil && frameAt == offsetAt
        let detail = "swapped=\(swapped) samples=\(samples.count) frameChangedAtTick=\(frameAt.map(String.init) ?? "never") offsetChangedAtTick=\(offsetAt.map(String.init) ?? "never")"
        print("SCROLLGATE G2swap \(same ? "PASS" : "FAIL") \(detail)")
        #expect(same, "\(detail)")
        await rig.session?.end()
    }

    /// With the header and the input box pinned, the picture's own copies of
    /// them do not show in the body: the picture is masked to the rows between
    /// the strips, wherever the offset puts it.
    @Test func theSlidingPictureIsMaskedToTheBandBetweenThePinnedStrips() async throws {
        let rig = try await Self.rig(pinned: true)
        defer { rig.window.isHidden = true }
        let rows = min(rig.view.measuredGrid?.rows ?? 20, 30)
        rig.view.beginSlide()
        rig.view.scrollTouch(translationY: 3 * rig.rowHeight)
        rig.view.receive(Self.screen(top: 97, rows: rows, pinned: true))
        let learned = await Self.eventually(timeout: .seconds(3)) { strips(rig.view).count == 2 }
        #expect(learned)
        rig.view.liftSlide(gliding: false)
        _ = await Self.eventually(timeout: .seconds(3)) { strips(rig.view).isEmpty }
        rig.view.beginSlide()
        let slide = rig.rowHeight * 0.9
        rig.view.scrollTouch(translationY: slide)
        let pinned = await Self.eventually(timeout: .seconds(3)) { strips(rig.view).count == 2 }
        #expect(pinned)
        #expect(rig.view.layer.mask != nil)
        let mask = try #require(rig.view.layer.mask)
        let band = rig.view.convert(mask.frame, to: rig.view.superview)
        let top = try #require(strips(rig.view).min { $0.frame.minY < $1.frame.minY })
        let bottom = try #require(strips(rig.view).max { $0.frame.minY < $1.frame.minY })
        #expect(abs(band.minY - top.frame.maxY) < 0.5, "mask top \(band.minY) vs strip bottom \(top.frame.maxY)")
        #expect(abs(band.maxY - bottom.frame.minY) < 0.5, "mask bottom \(band.maxY) vs strip top \(bottom.frame.minY)")
        await rig.session?.end()
    }
}
