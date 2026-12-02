#if DEBUG
import Darwin
import Foundation
import QuartzCore
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// The Swarms tab shows `swarm board` in a terminal. This replays a capture of that board through the production
/// path: `SwarmBoardScreen` over a `SwarmTerminalStore`, the bytes arriving as an attach's output does, so they reach
/// the surface through the store's feed. A display-link probe reads the frame gaps, the bytes sent each second and
/// the process footprint; the rendered viewport at the end is compared with the same stream sent to a second board
/// all at once.
///
/// The capture is script(1) output with no timing: a replay sends it at a uniform byte rate (the capture's mean,
/// times the speed), which loses the original redraw bursts. Copies of it joined end to end are a throughput stress
/// test and say nothing about a room ten times the size. Run it with the capture's path in
/// `HEELER_SWARMBOARD_TTYREC` (`TEST_RUNNER_` prefixed for xcodebuild); without it the suite is skipped.
@MainActor
@Suite("Swarm board terminal replay", .serialized, .enabled(if: SwarmBoardReplay.capturePath != nil))
struct SwarmBoardTerminalReplayTests {
    private static let frameBudgetMilliseconds = 33.4
    private static let footprintGrowthBudgetMB = 16.0

    /// The grid the capture was recorded at: the replay's window is sized to it.
    @Test func atTheRateItWasCapturedAtItsOwnGridKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.capturegrid.1x", speed: 1, copies: 1, size: .capture)
    }

    @Test func atFourTimesTheRateAtItsOwnGridKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.capturegrid.4x", speed: 4, copies: 1, size: .capture)
    }

    /// Ten copies joined end to end, in the same 45 s: ten times the bytes a second, the same board.
    @Test func tenTimesTheBytesAtItsOwnGridKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.capturegrid.10xbytes", speed: 1, copies: 10, size: .capture)
    }

    /// The 60x50 stream into a phone-width board. Its grid is not the one it was recorded at, so the picture is
    /// not the board's: this reads the cost of the width, not what the board looks like there.
    @Test func atThePhoneWidthTheCaptureReplayedAtItsOwnRateKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.phonewidth.1x", speed: 1, copies: 1, size: .phone)
    }

    private enum Size {
        case capture
        case phone
    }

    private struct Second {
        var frames = 0
        var worstGap = 0.0
        var late = 0
        var bytes = 0
        var footprintMB = 0.0
    }

    /// Reads the gap between display ticks, and bins what the replay did in the same second.
    @MainActor private final class Probe: NSObject {
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private var began: CFTimeInterval = 0
        private(set) var seconds: [Second] = [Second()]
        private(set) var gaps: [Double] = []

        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            link?.invalidate()
            link = nil
        }

        private func bin() -> Int {
            let index = began > 0 ? max(0, Int(CACurrentMediaTime() - began)) : 0
            while seconds.count <= index { seconds.append(Second()) }
            return index
        }

        func sent(bytes: Int) {
            seconds[bin()].bytes += bytes
        }

        func sampleFootprint(_ megabytes: Double) {
            seconds[bin()].footprintMB = megabytes
        }

        @objc private func tick(_ link: CADisplayLink) {
            if began == 0 { began = link.timestamp }
            defer { last = link.timestamp }
            guard last > 0 else { return }
            let gap = (link.timestamp - last) * 1000
            gaps.append(gap)
            let index = bin()
            seconds[index].frames += 1
            seconds[index].worstGap = max(seconds[index].worstGap, gap)
            if gap > SwarmBoardTerminalReplayTests.frameBudgetMilliseconds { seconds[index].late += 1 }
        }
    }

    /// `SwarmBoardScreen` in a window over a scripted attach, its settings in a suite of its own.
    @MainActor private final class Rig {
        let transport = ScriptedTransport()
        let session: SwarmTerminalStore
        let window: UIWindow
        private let suite = "swarm-replay-" + UUID().uuidString
        private let defaults: UserDefaults

        init(width: CGFloat, height: CGFloat) throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            let settings = TerminalSettings(
                themes: .init(defaults: defaults), zoom: .init(defaults: defaults),
                fonts: .init(defaults: defaults), snippets: .init(defaults: defaults))
            let transport = transport
            session = SwarmTerminalStore(
                hostID: UUID(), generation: nil,
                launch: SwarmBoardLaunch(source: .live(room: "room"), mode: .board)!,
                runTerminal: { request, handler in
                    let attach = try await transport.attachTerminal(request)
                    try await handler.runEndingSession(attach)
                })
            let board = SwarmBoardScreen(
                session: session, terminal: settings, themeAppearance: .dark, keyboard: SwarmBoardKeyboard())
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            window.rootViewController = UIHostingController(
                rootView: board.defaultAppStorage(defaults).transaction { $0.animation = nil })
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
        }

        var terminal: HeelerTerminalView? {
            func visit(_ view: UIView) -> HeelerTerminalView? {
                if let found = view as? HeelerTerminalView { return found }
                for child in view.subviews { if let found = visit(child) { return found } }
                return nil
            }
            return visit(window)
        }

        func waitForLiveAttach() async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                if await transport.hasLiveAttachSession { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            Issue.record("the board never attached")
            throw RigTimeout()
        }

        /// Grows the window until the board's terminal measures at least `cols` x `rows`.
        func fit(cols: Int, rows: Int) async throws {
            for _ in 0..<4 {
                window.layoutIfNeeded()
                guard let view = terminal, let grid = view.measuredGrid else {
                    try await Task.sleep(for: .milliseconds(50))
                    continue
                }
                let cell = view.gridPointMapper.cellSize
                let width = max(0, CGFloat(cols) * cell.width + 2 - view.bounds.width)
                let height = max(0, CGFloat(rows) * cell.height + 2 - view.bounds.height)
                if grid.cols >= cols && grid.rows >= rows { return }
                window.frame.size = CGSize(width: window.frame.width + width, height: window.frame.height + height)
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        func viewport() -> String { terminal?.terminalSession.readViewportText() ?? "" }

        /// The viewport once two reads a third of a second apart agree.
        func settledViewport() async throws -> String {
            var previous = viewport()
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(300))
                let now = viewport()
                if now == previous { return now }
                previous = now
            }
            return previous
        }

        func close() async {
            window.isHidden = true
            window.rootViewController = nil
            await session.terminal.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private struct RigTimeout: Error {}

    private static func footprintMB() -> Double {
        #if targetEnvironment(simulator)
            do { return Double(try ProcessMemorySample.current().footprintBytes) / 1_048_576 } catch {
                Issue.record("the process footprint could not be read: \(error)")
                return 0
            }
        #else
            return 0
        #endif
    }

    private static func relievedFootprintMB() -> Double {
        malloc_zone_pressure_relief(nil, 0)
        return footprintMB()
    }

    private static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
    }

    private static func round(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    private static func mountedRig(_ size: Size) async throws -> Rig {
        let rig = try Rig(width: 390, height: size == .phone ? 844 : 700)
        if size == .capture { try await rig.fit(cols: 60, rows: 50) }
        try await rig.waitForLiveAttach()
        _ = await rig.transport.emitAttachOutput(Data("\u{1B}[?1049h\u{1B}[?1000h\u{1B}[?1006h".utf8))
        try await Task.sleep(for: .milliseconds(300))
        return rig
    }

    private func replay(label: String, speed: Double, copies: Int, size: Size) async throws {
        let capture = try #require(SwarmBoardReplay.capture(), "the capture could not be read")
        let stream = (0..<copies).reduce(into: Data()) { $0.append(capture) }

        let reference = try await Self.mountedRig(size)
        _ = await reference.transport.emitAttachOutput(stream)
        let expected = try await reference.settledViewport()
        let referenceGrid = reference.terminal?.measuredGrid
        await reference.close()
        #expect(expected.contains("esc back"), "the board's key legend never reached the reference viewport")

        let rig = try await Self.mountedRig(size)
        let grid = rig.terminal?.measuredGrid
        #expect(grid?.cols == referenceGrid?.cols && grid?.rows == referenceGrid?.rows, "the two boards measured different grids")
        if size == .capture {
            #expect((grid?.cols ?? 0) >= 60 && (grid?.rows ?? 0) >= 50, "the board measured \(String(describing: grid)), under 60x50")
        }
        let baseMB = Self.relievedFootprintMB()

        let rate = Double(capture.count) / SwarmBoardReplay.capturedSeconds * speed * Double(copies)
        let duration = Double(stream.count) / rate
        let probe = Probe()
        probe.start()
        let began = ContinuousClock.now
        var sent = 0
        var sampled = 0
        var midChecked = false
        while sent < stream.count {
            try await Task.sleep(for: .milliseconds(8))
            let elapsed = Self.seconds(since: began)
            let due = min(stream.count, Int(elapsed * rate))
            guard due > sent else { continue }
            let piece = stream.subdata(in: sent..<due)
            _ = await rig.transport.emitAttachOutput(piece)
            probe.sent(bytes: piece.count)
            sent = due
            if Int(elapsed) > sampled {
                sampled = Int(elapsed)
                probe.sampleFootprint(Self.footprintMB())
            }
            if !midChecked, elapsed > duration / 2 {
                midChecked = true
                let middle = rig.viewport()
                #expect(middle.contains("esc back"), "half way the board's key legend was not on screen")
                #expect(middle.filter { !$0.isWhitespace }.count > 200, "half way the board was close to blank")
            }
        }
        let lastSent = ContinuousClock.now
        var drained = rig.viewport() == expected
        while !drained, Self.seconds(since: lastSent) < 15 {
            try await Task.sleep(for: .milliseconds(100))
            drained = rig.viewport() == expected
        }
        let drainSeconds = Self.seconds(since: lastSent)
        probe.stop()
        let endMB = Self.relievedFootprintMB()
        await rig.close()

        for (index, second) in probe.seconds.enumerated() where second.frames > 0 {
            print(
                "PERF \(label).second n=\(index) frames=\(second.frames) worstGapMs=\(Self.round(second.worstGap)) "
                    + "late=\(second.late) bytesSent=\(second.bytes) footprintMB=\(Self.round(second.footprintMB))")
        }
        let worstGap = probe.gaps.max() ?? 0
        let late = probe.gaps.filter { $0 > Self.frameBudgetMilliseconds }.count
        let growth = endMB - baseMB
        print(
            "PERF \(label) grid=\(grid.map { "\($0.cols)x\($0.rows)" } ?? "?") bytes=\(stream.count) seconds=\(Self.round(duration)) "
                + "frames=\(probe.gaps.count) p50GapMs=\(Self.round(Self.percentile(probe.gaps, 0.5))) "
                + "p99GapMs=\(Self.round(Self.percentile(probe.gaps, 0.99))) worstGapMs=\(Self.round(worstGap)) late=\(late) "
                + "drainedAfterLastSendS=\(Self.round(drainSeconds)) viewportMatchesReference=\(drained) "
                + "baseMB=\(Self.round(baseMB)) endMB=\(Self.round(endMB)) growthMB=\(Self.round(growth))")

        #expect(drained, "the board's viewport still differed from the reference \(drainSeconds) s after the last byte was sent")
        #expect(probe.gaps.count >= Int(duration * 30), "the display link ticked \(probe.gaps.count) times in \(duration) s")
        #expect(worstGap <= Self.frameBudgetMilliseconds, "a frame came \(worstGap) ms after the one before it")
        #expect(growth <= Self.footprintGrowthBudgetMB, "the process holds \(growth) MB more after the replay")
        #if targetEnvironment(simulator)
            #expect(baseMB > 0 && endMB > 0, "the footprint was not read")
        #endif
    }
}

enum SwarmBoardReplay {
    static let capturedSeconds = 45.0

    static var capturePath: String? {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["HEELER_SWARMBOARD_TTYREC"], FileManager.default.fileExists(atPath: path) { return path }
        return nil
    }

    static func capture() -> Data? {
        capturePath.flatMap { FileManager.default.contents(atPath: $0) }
    }
}
#endif
