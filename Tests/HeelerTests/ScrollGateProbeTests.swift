import CoreGraphics
import Foundation
import IOSurface
import QuartzCore
import Testing
import UIKit

@testable import Heeler

/// The three gates the smooth-scroll slide stands on, each a pass/fail line
/// beginning `SCROLLGATE`. They host a real terminal view, so they run in the
/// Simulator with the rest of HeelerTests.
@MainActor
@Suite("Scroll gates", .serialized)
struct ScrollGateProbeTests {
    private final class Sizes {
        var calls: [(cols: Int, rows: Int)] = []
    }

    private struct Host {
        let window: UIWindow
        let container: UIView
        let view: HeelerTerminalView
        let sizes: Sizes
    }

    private static func host() async throws -> Host {
        let sizes = Sizes()
        let view = TerminalScreenView.makeConfiguredTerminal(onSizeChanged: { cols, rows in
            sizes.calls.append((cols, rows))
        })
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        container.backgroundColor = .magenta
        let controller = UIViewController()
        controller.view.addSubview(container)
        view.frame = container.bounds
        container.addSubview(view)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        try #require(await eventually { window.layoutIfNeeded(); return view.measuredGrid != nil })
        return Host(window: window, container: container, view: view, sizes: sizes)
    }

    private static func fill(_ view: HeelerTerminalView, prefix: String, rows: Int) {
        var text = "\u{1B}[2J\u{1B}[H"
        for row in 0..<rows { text += "\(prefix) \(String(row + 100)) ████ the quick brown fox\r\n" }
        view.receive(Data(text.utf8))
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

    private static func pause(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    /// How many pixels differ from the top-left pixel, which is background.
    private static func inkedPixels(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 0 }
        let width = cg.width, height = cg.height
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
        let (r, g, b) = (bytes[0], bytes[1], bytes[2])
        var count = 0
        for index in stride(from: 0, to: bytes.count, by: 4)
        where bytes[index] != r || bytes[index + 1] != g || bytes[index + 2] != b {
            count += 1
        }
        return count
    }

    private static func report(_ gate: String, _ passed: Bool, _ detail: String) {
        print("SCROLLGATE \(gate) \(passed ? "PASS" : "FAIL") \(detail)")
    }

    // MARK: G1

    /// A transform on the terminal view moves the picture without a resize:
    /// the grid, the size reports and the bounds stay as they were.
    @Test func g1ATransformDoesNotRelayoutTheGrid() async throws {
        let host = try await Self.host()
        defer { host.window.isHidden = true }
        Self.fill(host.view, prefix: "g1", rows: 40)
        await Self.pause(300)
        let grid = try #require(host.view.measuredGrid)
        let bounds = host.view.bounds
        let calls = host.sizes.calls.count
        let sublayerFrames = Self.surfaceFrames(host.view)
        var moved: [String] = []
        for dy: CGFloat in [-3, 11.5, -17, -40, 0] {
            host.view.transform = CGAffineTransform(translationX: 0, y: dy)
            host.window.layoutIfNeeded()
            await Self.pause(120)
            moved.append("dy=\(dy) grid=\(host.view.measuredGrid.map { "\($0.columns)x\($0.rows)" } ?? "nil") bounds=\(host.view.bounds.size) sizeCalls=\(host.sizes.calls.count - calls)")
        }
        let unchanged = host.view.measuredGrid.map { $0.columns == grid.columns && $0.rows == grid.rows } == true
            && host.view.bounds == bounds
            && host.sizes.calls.count == calls
            && Self.surfaceFrames(host.view) == sublayerFrames
        Self.report("G1", unchanged, moved.joined(separator: "; "))
        #expect(unchanged)
    }

    private static func surfaceFrames(_ view: UIView) -> [CGRect] {
        (view.layer.sublayers ?? []).filter { !($0.delegate is UIView) }.map(\.frame)
    }

    // MARK: G2

    /// What the surface layer holds now, as a value that changes when a new
    /// frame is handed to the render server: the IOSurface and its seed.
    private static func frameToken(_ view: UIView) -> String? {
        for layer in view.layer.sublayers ?? [] where !(layer.delegate is UIView) {
            guard let contents = layer.contents else { continue }
            let object = contents as CFTypeRef
            guard CFGetTypeID(object) == IOSurfaceGetTypeID() else { return "other:\(type(of: contents))" }
            let surface = unsafeBitCast(object, to: IOSurfaceRef.self)
            return "\(Int(bitPattern: Unmanaged.passUnretained(surface).toOpaque())):\(IOSurfaceGetSeed(surface))"
        }
        return nil
    }

    /// The app can tell, within a few display frames, that a new frame has been
    /// handed over after the Host's bytes arrive: the surface layer's contents
    /// change token moves, and it moves after the bytes and not before.
    @Test func g2TheAppCanTellWhenANewFrameIsOnScreen() async throws {
        let host = try await Self.host()
        defer { host.window.isHidden = true }
        Self.fill(host.view, prefix: "g2a", rows: 30)
        await Self.pause(300)
        var latencies: [Double] = []
        var last = Self.frameToken(host.view)
        var stable = true
        for round in 0..<8 {
            await Self.pause(200)
            let quiet = Self.frameToken(host.view)
            if quiet != last { stable = false }
            last = quiet
            let start = ContinuousClock.now
            Self.fill(host.view, prefix: "g2\(round)", rows: 30 + round)
            let moved = await Self.eventually(timeout: .seconds(1)) { Self.frameToken(host.view) != last }
            let elapsed = ContinuousClock.now - start
            guard moved else { break }
            latencies.append(Double(elapsed.components.attoseconds) / 1e15)
            last = Self.frameToken(host.view)
        }
        let kind = Self.frameToken(host.view) ?? "none"
        let passed = latencies.count == 8 && !kind.hasPrefix("other") && kind != "none"
        let sorted = latencies.sorted()
        Self.report(
            "G2", passed,
            "token=\(kind) detected=\(latencies.count)/8 idleStable=\(stable) latencyMs min=\(sorted.first ?? -1) max=\(sorted.last ?? -1) all=\(latencies.map { Int($0) })")
        #expect(passed)
    }

    // MARK: G3

    /// A snapshot of the drawn frame has ink in it, also while the view is
    /// offset, so it can fill the strip a slide uncovers.
    @Test func g3ASnapshotOfTheCurrentFrameIsNotBlank() async throws {
        let host = try await Self.host()
        defer { host.window.isHidden = true }
        Self.fill(host.view, prefix: "g3", rows: 40)
        let baseline = Self.frameToken(host.view)
        _ = await Self.eventually(timeout: .seconds(2)) { Self.frameToken(host.view) != baseline }
        await Self.pause(150)
        let still = try #require(host.view.snapshotImage())
        let stillInk = Self.inkedPixels(still)
        host.view.transform = CGAffineTransform(translationX: 0, y: -13)
        await Self.pause(100)
        let offset = try #require(host.view.snapshotImage())
        let offsetInk = Self.inkedPixels(offset)
        host.view.transform = .identity
        let total = Int(still.size.width * still.scale * still.size.height * still.scale)
        let passed = stillInk > total / 200 && offsetInk > total / 200
        Self.report("G3", passed, "pixels=\(total) inkStill=\(stillInk) inkOffset=\(offsetInk) scale=\(still.scale)")
        #expect(passed)
    }
}
