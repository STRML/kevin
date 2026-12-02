import CoreGraphics
import Foundation
import Testing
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
        let rowHeight: CGFloat
    }

    private static func rig(cmux: Bool = true) async throws -> Rig {
        let view = TerminalScreenView.makeConfiguredTerminal()
        var session: TerminalAttachSession?
        if cmux {
            let pane = CmuxPaneAttach(surfaceID: "P", write: { _ in }, release: {})
            let opened = pane.open()
            let controller = TerminalInputController()
            let generation = controller.beginSession(writer: { opened.send($0) }, cmuxPane: pane)
            controller.sessionDidBecomeLive(generation)
            view.inputController = controller
            session = opened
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
        view.receive(screen(top: 100, rows: min(view.measuredGrid?.rows ?? 20, 30)))
        try #require(await eventually { view.terminalSession.readViewportText()?.contains("line 100 ") == true })
        return Rig(window: window, view: view, session: session, rowHeight: view.gridPointMapper.cellSize.height)
    }

    private static func screen(top: Int, rows: Int) -> Data {
        var text = ""
        for row in 0..<rows { text += "\u{1B}[\(row + 1);1H\u{1B}[2Kline \(top + row) of the document" }
        return Data(text.utf8)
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
}
