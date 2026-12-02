#if DEBUG
import Darwin
import Foundation
import QuartzCore
import Testing
import UIKit

@testable import Heeler

/// The Swarms tab shows `swarm board` in a terminal. A 45 s capture of that board on the real heeler-cmux room
/// (script(1) output with no timing, 60x50) is replayed into a mounted terminal view at a byte rate that finishes
/// it in `45 s / speed`, with a display-link probe reading the frame gaps, the cost of each feed on the main
/// thread, the bytes parsed each second and the process footprint. Run it with the capture's path in
/// `HEELER_SWARMBOARD_TTYREC`; without it the suite is skipped.
@MainActor
@Suite("Swarm board terminal replay", .serialized, .enabled(if: SwarmBoardReplay.capturePath != nil))
struct SwarmBoardTerminalReplayTests {
    private static let frameBudgetMilliseconds = 33.4
    private static let footprintGrowthBudgetMB = 16.0

    @Test func atTheRateItWasCapturedItKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.1x", speed: 1, copies: 1, size: .capture)
    }

    @Test func atFourTimesTheRateItKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.4x", speed: 4, copies: 1, size: .capture)
    }

    /// Ten rooms' worth of redraws, at the rate they would arrive in the same 45 s.
    @Test func tenTimesTheBytesInTheSameTimeKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.10x", speed: 1, copies: 10, size: .capture)
    }

    /// The same stream into a view as wide as the user's phone, whose grid is not the 60x50 it was captured at.
    @Test func atThePhoneWidthItKeepsEveryFrameAndStaysFlat() async throws {
        try await replay(label: "swarmboard.phone.1x", speed: 1, copies: 1, size: .phone)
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
        var worstFeed = 0.0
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

        private var currentIndex: Int {
            guard began > 0 else { return 0 }
            return max(0, Int(CACurrentMediaTime() - began))
        }

        private func bin() -> Int {
            let index = currentIndex
            while seconds.count <= index { seconds.append(Second()) }
            return index
        }

        func fed(bytes: Int, seconds took: Double) {
            let index = bin()
            seconds[index].bytes += bytes
            seconds[index].worstFeed = max(seconds[index].worstFeed, took * 1000)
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

    private static func mount(_ size: Size) async throws -> (window: UIWindow, view: HeelerTerminalView) {
        let view = TerminalScreenView.makeConfiguredTerminal()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: size == .phone ? 700 : 600))
        controller.view.addSubview(container)
        view.frame = container.bounds
        container.addSubview(view)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        try await waitUntil { window.layoutIfNeeded(); return view.measuredGrid != nil }
        guard size == .capture else { return (window, view) }
        let cell = view.gridPointMapper.cellSize
        container.frame.size = CGSize(width: cell.width * 60 + 4, height: cell.height * 50 + 4)
        view.frame = container.bounds
        window.layoutIfNeeded()
        try await waitUntil { window.layoutIfNeeded(); return view.measuredGrid.map { $0.cols >= 60 && $0.rows >= 50 } ?? false }
        return (window, view)
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            #expect(ContinuousClock.now < deadline, "the terminal view never measured its grid")
            guard ContinuousClock.now < deadline else { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
    }

    private func replay(label: String, speed: Double, copies: Int, size: Size) async throws {
        let capture = try #require(SwarmBoardReplay.capture(), "the capture could not be read")
        let stream = (0..<copies).reduce(into: Data()) { $0.append(capture) }
        let (window, view) = try await Self.mount(size)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        view.receive(Data("\u{1B}[?1049h\u{1B}[?1000h\u{1B}[?1006h".utf8))
        try await Task.sleep(for: .milliseconds(500))
        let baseMB = Self.relievedFootprintMB()
        let grid = view.measuredGrid.map { "\($0.cols)x\($0.rows)" } ?? "?"

        let rate = Double(capture.count) / SwarmBoardReplay.capturedSeconds * speed * Double(copies)
        let duration = Double(stream.count) / rate
        let probe = Probe()
        probe.start()
        let began = ContinuousClock.now
        var delivered = 0
        var lastSample = 0
        var feeds: [Double] = []
        while delivered < stream.count {
            try await Task.sleep(for: .milliseconds(8))
            let elapsed = Double((ContinuousClock.now - began).components.seconds)
                + Double((ContinuousClock.now - began).components.attoseconds) / 1e18
            let due = min(stream.count, Int(elapsed * rate))
            guard due > delivered else { continue }
            let piece = stream.subdata(in: delivered..<due)
            let start = CACurrentMediaTime()
            view.receiveTracked(piece)
            probe.fed(bytes: piece.count, seconds: CACurrentMediaTime() - start)
            feeds.append((CACurrentMediaTime() - start) * 1000)
            delivered = due
            if Int(elapsed) > lastSample {
                lastSample = Int(elapsed)
                probe.sampleFootprint(Self.footprintMB())
            }
        }
        try await Task.sleep(for: .milliseconds(500))
        probe.stop()
        let endMB = Self.relievedFootprintMB()

        for (index, second) in probe.seconds.enumerated() where second.frames > 0 {
            print(
                "PERF \(label).second n=\(index) frames=\(second.frames) worstGapMs=\(Self.round(second.worstGap)) "
                    + "late=\(second.late) bytes=\(second.bytes) worstFeedMs=\(Self.round(second.worstFeed)) "
                    + "footprintMB=\(Self.round(second.footprintMB))")
        }
        let worstGap = probe.gaps.max() ?? 0
        let late = probe.gaps.filter { $0 > Self.frameBudgetMilliseconds }.count
        let growth = endMB - baseMB
        print(
            "PERF \(label) grid=\(grid) bytes=\(stream.count) seconds=\(Self.round(duration)) frames=\(probe.gaps.count) "
                + "p50GapMs=\(Self.round(Self.percentile(probe.gaps, 0.5))) p99GapMs=\(Self.round(Self.percentile(probe.gaps, 0.99))) "
                + "worstGapMs=\(Self.round(worstGap)) late=\(late) feeds=\(feeds.count) "
                + "p95FeedMs=\(Self.round(Self.percentile(feeds, 0.95))) worstFeedMs=\(Self.round(feeds.max() ?? 0)) "
                + "baseMB=\(Self.round(baseMB)) endMB=\(Self.round(endMB)) growthMB=\(Self.round(growth))")

        #expect(probe.gaps.count >= Int(duration * 30), "the display link ticked \(probe.gaps.count) times in \(duration) s")
        #expect(worstGap <= Self.frameBudgetMilliseconds, "a frame came \(worstGap) ms after the one before it")
        #expect(growth <= Self.footprintGrowthBudgetMB, "the process holds \(growth) MB more after the replay")
        #if targetEnvironment(simulator)
            #expect(baseMB > 0 && endMB > 0, "the footprint was not read")
        #endif
    }

    private static func round(_ value: Double) -> Double { (value * 100).rounded() / 100 }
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
