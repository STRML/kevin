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
/// `HEELER_SWARMBOARD_TTYREC` (`TEST_RUNNER_` prefixed for xcodebuild). Without it the suite is skipped; a path
/// that cannot be read fails it. A heartbeat off the main thread reads the longest wait of the main queue, and the
/// footprint is read raw at its peak and after the allocator hands back what it has freed.
@MainActor
@Suite("Swarm board terminal replay", .serialized, .enabled(if: SwarmBoardReplay.configuredPath != nil))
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

    /// The 60x50 stream into a board in a 390 x 844 window. This is a constrained width, not a folded Duo layout, and
    /// its grid is not the one the stream was recorded at: it reads the cost of the width, not the board there.
    @Test func inA390PointWindowTheCaptureReplayedAtItsOwnRateKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.window390x844.1x", speed: 1, copies: 1, size: .window(390, 844))
    }

    /// The same stream in a window the size of the Duo's outer panel (466 x 678). It is the window's size only: the
    /// folded layout and the grid the board would be recorded at there are not checked.
    @Test func inA466x678WindowTheCaptureReplayedAtItsOwnRateKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.window466x678.1x", speed: 1, copies: 1, size: .window(466, 678))
    }

    private enum Size {
        case capture
        case window(CGFloat, CGFloat)

        var isCapture: Bool {
            if case .capture = self { return true }
            return false
        }

        var windowSize: CGSize {
            switch self {
            case .capture: CGSize(width: 390, height: 700)
            case .window(let width, let height): CGSize(width: width, height: height)
            }
        }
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

    /// A timer off the main thread that asks the main queue to answer every 5 ms: the longest wait for an answer is
    /// the longest the main thread went without serving its queue, whether or not a frame was due.
    private final class Heartbeat: @unchecked Sendable {
        private let lock = NSLock()
        private var worst = 0.0
        private var timer: DispatchSourceTimer?
        private let queue = DispatchQueue(label: "swarm-replay.heartbeat", qos: .userInteractive)

        func start() {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5))
            timer.setEventHandler { [weak self] in
                let asked = CACurrentMediaTime()
                DispatchQueue.main.async {
                    guard let self else { return }
                    let waited = (CACurrentMediaTime() - asked) * 1000
                    self.lock.lock()
                    self.worst = max(self.worst, waited)
                    self.lock.unlock()
                }
            }
            timer.resume()
            self.timer = timer
        }

        func stop() -> Double {
            timer?.cancel()
            timer = nil
            lock.lock()
            defer { lock.unlock() }
            return worst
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

        /// Grows the window until the board's terminal measures at least `cols` x `rows`. The surface keeps padding
        /// inside its bounds, so each pass adds the cells the measurement is short by instead of sizing from the bounds.
        func fit(cols: Int, rows: Int) async throws {
            for _ in 0..<8 {
                window.layoutIfNeeded()
                guard let view = terminal, let grid = view.measuredGrid else {
                    try await Task.sleep(for: .milliseconds(50))
                    continue
                }
                if grid.columns >= cols && grid.rows >= rows { return }
                let cell = view.gridPointMapper.cellSize
                let width = grid.columns >= cols ? 0 : CGFloat(cols - grid.columns) * cell.width + 2
                let height = grid.rows >= rows ? 0 : CGFloat(rows - grid.rows) * cell.height + 2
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

        private var closed = false
        private var stopping: Task<Void, Never>?

        /// Safe to call twice and from a `defer`: the attach is stopped by a task of its own.
        func close() {
            guard !closed else { return }
            closed = true
            window.isHidden = true
            window.rootViewController = nil
            let session = session
            stopping = Task { await session.terminal.stop() }
            defaults.removePersistentDomain(forName: suite)
        }

        /// Returns once the attach `close()` asked to stop has stopped.
        func waitUntilStopped() async {
            await stopping?.value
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
        let rig = try Rig(width: size.windowSize.width, height: size.windowSize.height)
        do {
            if size.isCapture { try await rig.fit(cols: 60, rows: 50) }
            try await rig.waitForLiveAttach()
            try await Task.sleep(for: .milliseconds(300))
        } catch {
            rig.close()
            throw error
        }
        return rig
    }

    private func replay(label: String, speed: Double, copies: Int, size: Size) async throws {
        let path = try #require(SwarmBoardReplay.configuredPath)
        let capture = try #require(SwarmBoardReplay.capture(), "the capture at \(path) could not be read")
        let marker = "REPLAY-END-\(UUID().uuidString.prefix(8))"
        var stream = Data()
        for _ in 0..<copies { stream.append(capture) }
        stream.append(Data("\u{1B}[1;1H\u{1B}[2K\(marker)".utf8))

        let reference = try await Self.mountedRig(size)
        defer { reference.close() }
        let referenceAccepted = await reference.transport.emitAttachOutput(stream)
        #expect(referenceAccepted, "the reference attach refused the stream")
        let expected = try await reference.settledViewport()
        let referenceMeasured = reference.terminal?.measuredGrid
        reference.close()
        await reference.waitUntilStopped()
        #expect(expected.contains("esc back"), "the board's key legend never reached the reference viewport")
        #expect(expected.contains(marker), "the end-of-stream marker never reached the reference viewport")

        let rig = try await Self.mountedRig(size)
        defer { rig.close() }
        let terminal = try #require(rig.terminal, "the board mounted no terminal view")
        let referenceGrid = try #require(referenceMeasured, "the reference board never measured a grid")
        let grid = try #require(terminal.measuredGrid, "the board never measured a grid")
        let visible = terminal.window != nil && !terminal.isHidden && terminal.bounds.width > 0 && terminal.bounds.height > 0
        #expect(visible, "the board's terminal view was not mounted and visible")
        #expect(grid == referenceGrid, "the boards measured \(grid) and \(referenceGrid)")
        if size.isCapture {
            #expect(grid.columns >= 60 && grid.rows >= 50, "the board measured \(grid), under 60x50")
        }
        let baseMB = Self.relievedFootprintMB()
        var peakMB = baseMB

        let rate = Double(capture.count) / SwarmBoardReplay.capturedSeconds * speed * Double(copies)
        let duration = Double(stream.count) / rate
        let probe = Probe()
        let heartbeat = Heartbeat()
        probe.start()
        heartbeat.start()
        var heartbeatWorst: Double?
        defer {
            probe.stop()
            if heartbeatWorst == nil { _ = heartbeat.stop() }
        }
        let began = ContinuousClock.now
        var sent = 0
        var sampledSecond = 0
        var lastPeakSample = ContinuousClock.now
        var midChecked = false
        var refused = 0
        while sent < stream.count {
            try await Task.sleep(for: .milliseconds(8))
            let elapsed = Self.seconds(since: began)
            let due = min(stream.count, Int(elapsed * rate))
            guard due > sent else { continue }
            let piece = stream.subdata(in: sent..<due)
            if await !rig.transport.emitAttachOutput(piece) { refused += 1 }
            probe.sent(bytes: piece.count)
            sent = due
            if Self.seconds(since: lastPeakSample) >= 0.25 {
                lastPeakSample = ContinuousClock.now
                let now = Self.footprintMB()
                peakMB = max(peakMB, now)
                if Int(elapsed) > sampledSecond {
                    sampledSecond = Int(elapsed)
                    probe.sampleFootprint(now)
                }
            }
            if !midChecked, elapsed > duration / 2 {
                midChecked = true
                let middle = rig.viewport()
                #expect(middle.contains("esc back"), "half way the board's key legend was not on screen")
                #expect(middle.filter { !$0.isWhitespace }.count > 200, "half way the board was close to blank")
            }
        }
        let sendSeconds = Self.seconds(since: began)
        let lastSent = ContinuousClock.now
        func consumed() -> Bool {
            let now = rig.viewport()
            return now.contains(marker) && now == expected
        }
        var drained = consumed()
        while !drained, Self.seconds(since: lastSent) < 15 {
            try await Task.sleep(for: .milliseconds(100))
            drained = consumed()
        }
        let drainSeconds = Self.seconds(since: lastSent)
        probe.stop()
        let worstStall = heartbeat.stop()
        heartbeatWorst = worstStall
        peakMB = max(peakMB, Self.footprintMB())
        let endMB = Self.relievedFootprintMB()
        rig.close()

        for (index, second) in probe.seconds.enumerated() where second.frames > 0 {
            let fields: [String] = [
                "PERF \(label).second n=\(index)",
                "frames=\(second.frames)",
                "worstGapMs=\(Self.round(second.worstGap))",
                "late=\(second.late)",
                "bytesSent=\(second.bytes)",
                "footprintMB=\(Self.round(second.footprintMB))",
            ]
            print(fields.joined(separator: " "))
        }
        let worstGap = probe.gaps.max() ?? 0
        let late = probe.gaps.filter { $0 > Self.frameBudgetMilliseconds }.count
        let growth = endMB - baseMB
        let gridText: String = grid.description
        let p50Gap = Self.round(Self.percentile(probe.gaps, 0.5))
        let p99Gap = Self.round(Self.percentile(probe.gaps, 0.99))
        let summary: [String] = [
            "PERF \(label)",
            "grid=\(gridText)",
            "visible=\(visible)",
            "bytes=\(stream.count)",
            "plannedS=\(Self.round(duration))",
            "sendS=\(Self.round(sendSeconds))",
            "frames=\(probe.gaps.count)",
            "p50GapMs=\(p50Gap)",
            "p99GapMs=\(p99Gap)",
            "worstGapMs=\(Self.round(worstGap))",
            "late=\(late)",
            "worstMainStallMs=\(Self.round(worstStall))",
            "refusedEmissions=\(refused)",
            "drainedAfterLastSendS=\(Self.round(drainSeconds))",
            "viewportMatchesReference=\(drained)",
            "baseMB=\(Self.round(baseMB))",
            "peakMB=\(Self.round(peakMB))",
            "endMB=\(Self.round(endMB))",
            "growthMB=\(Self.round(growth))",
        ]
        print(summary.joined(separator: " "))

        #expect(refused == 0, "the attach refused \(refused) emissions")
        #expect(drained, "the board's viewport never showed the end-of-stream marker and the reference picture \(drainSeconds) s after the last byte was sent")
        #expect(probe.gaps.count >= Int(duration * 30), "the display link ticked \(probe.gaps.count) times in \(duration) s")
        #expect(worstGap <= Self.frameBudgetMilliseconds, "a frame came \(worstGap) ms after the one before it")
        #expect(worstStall <= Self.frameBudgetMilliseconds, "the main thread went \(worstStall) ms without serving its queue")
        #expect(growth <= Self.footprintGrowthBudgetMB, "the process holds \(growth) MB more after the replay")
        #if targetEnvironment(simulator)
            #expect(baseMB > 0 && endMB > 0, "the footprint was not read")
        #endif
    }
}

enum SwarmBoardReplay {
    static let capturedSeconds = 45.0

    /// The path a job was configured with. Naming one that is not there fails the suite, not skips it.
    static var configuredPath: String? {
        ProcessInfo.processInfo.environment["HEELER_SWARMBOARD_TTYREC"].flatMap { $0.isEmpty ? nil : $0 }
    }

    static func capture() -> Data? {
        configuredPath.flatMap { FileManager.default.contents(atPath: $0) }
    }
}
#endif
