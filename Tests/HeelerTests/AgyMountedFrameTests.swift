#if DEBUG
import Foundation
import QuartzCore
import Testing
import UIKit

@testable import Heeler

/// The whole path Sam sees for an Antigravity Chat: a transcript step lands on the Host, the engine reads it, the
/// timeline model builds and folds rows, the mounted controller applies and lays them out, and the next display-link
/// frame comes. A display link runs throughout and records the longest gap between frames, which is the longest the
/// main thread was busy. Runs the synthetic 13.5k-step shape at 1x and 10x, and the real copy when
/// HEELER_AGY_TRANSCRIPT names one. Prints one PERF line per arm. The frame timestamp is a frame opportunity on the
/// simulator, not proof of presentation on a phone.
@MainActor
@Suite("Antigravity Chat mounted frame cost", .serialized)
struct AgyMountedFrameTests {
    private static let id = "00000000-0000-4000-8000-0000000000ab"
    private static let path = "/home/dev/.gemini/antigravity-cli/brain/\(id)/.system_generated/logs/transcript_full.jsonl"
    private static let appendCount = 50

    @MainActor
    final class FrameProbe: NSObject {
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private(set) var longestGapMs = 0.0
        private(set) var frames = 0
        private(set) var hitches = 0
        private var waiters: [CheckedContinuation<CFTimeInterval, Never>] = []

        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            link?.invalidate()
            link = nil
            for waiter in waiters { waiter.resume(returning: CACurrentMediaTime()) }
            waiters = []
        }

        func resetGaps() {
            longestGapMs = 0
            hitches = 0
            frames = 0
            last = 0
        }

        @objc private func tick(_ link: CADisplayLink) {
            let now = link.timestamp
            if last > 0 {
                let gap = (now - last) * 1000
                longestGapMs = max(longestGapMs, gap)
                let budget = (link.targetTimestamp - link.timestamp) * 1000
                if gap > max(budget, 8.4) * 1.5 { hitches += 1 }
            }
            last = now
            frames += 1
            let ready = waiters
            waiters = []
            for waiter in ready { waiter.resume(returning: CACurrentMediaTime()) }
        }

        func nextFrame() async -> CFTimeInterval {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    private struct Stats {
        var values: [Double] = []
        mutating func add(_ value: Double) { values.append(value) }
        var mean: Double { values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count) }
        var worst: Double { values.max() ?? 0 }
        var p95: Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        }
        func line(_ name: String) -> String {
            String(format: "%@Mean=%.2f %@P95=%.2f %@Worst=%.2f", name, mean, name, p95, name, worst)
        }
    }

    private static func ms(_ start: CFTimeInterval, _ end: CFTimeInterval = CACurrentMediaTime()) -> Double {
        (end - start) * 1000
    }

    private struct Mounted {
        let controller: ChatTimelineController
        let window: UIWindow
        let model: ChatTimelineModel
        var revision = 0
    }

    private static func mount() throws -> Mounted {
        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let model = ChatTimelineModel()
        controller.timelineModel = model
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        return Mounted(controller: controller, window: window, model: model)
    }

    /// The app's own path from a snapshot to the screen: the model builds and folds rows off the main thread, then
    /// the controller applies them and lays out. Returns the main-thread milliseconds of apply plus layout.
    private static func show(_ snapshot: ChatConversationSnapshot, on mounted: inout Mounted) async -> Double {
        mounted.revision += 1
        let transcript = snapshot.transcript
        let signals = ChatTurnSignals(
            activity: .working, isBackgroundWorkRunning: false, foldsFinishedTurns: true, isLive: true,
            olderAwaitsUser: false)
        mounted.model.updateIfNeeded(
            conversation: 1,
            input: ChatTimelineInput(
                entries: transcript.entries, pending: [], older: snapshot.older, entriesRevision: mounted.revision),
            turns: transcript.turns, precedingTurnEnd: transcript.precedingTurnEnd, signals: signals, isReady: true)
        await mounted.model.settled()
        let start = CACurrentMediaTime()
        mounted.controller.apply(mounted.model.state)
        mounted.window.layoutIfNeeded()
        return ms(start)
    }

    private static func tailIsVisible(_ snapshot: ChatConversationSnapshot, in mounted: Mounted) -> Bool {
        guard let last = snapshot.transcript.entries.last else { return false }
        let timeline = mounted.controller.timeline
        let visible = CGRect(origin: timeline.contentOffset, size: timeline.bounds.size)
        guard let frame = mounted.controller.cellFrame(of: .entry(last.id)) else {
            // A folded or grouped tail entry has no cell of its own: being at the bottom is what follows it.
            return timeline.contentOffset.y + timeline.bounds.height >= timeline.contentSize.height - 2
        }
        return frame.intersects(visible)
    }

    private static func firstVisible(_ mounted: Mounted) -> (path: IndexPath, y: CGFloat)? {
        let timeline = mounted.controller.timeline
        guard let path = timeline.indexPathsForVisibleItems.min(),
            let attributes = timeline.layoutAttributesForItem(at: path)
        else { return nil }
        return (path, attributes.frame.minY - timeline.contentOffset.y)
    }

    /// How long each row took to measure, by row, for one phase.
    @MainActor
    final class RowCosts {
        private(set) var byRow: [ChatRowID: (count: Int, total: Double, worst: Double)] = [:]

        func note(_ id: ChatRowID, _ milliseconds: Double) {
            let old = byRow[id] ?? (0, 0, 0)
            byRow[id] = (old.count + 1, old.total + milliseconds, max(old.worst, milliseconds))
        }
    }

    private static func rowKind(_ row: ChatRow) -> String {
        String(String(describing: row.content).prefix { $0 != "(" })
    }

    /// Prints what measuring cost by kind of row, and the rows that took over 2 ms. Only kinds, sizes and row ids,
    /// never a row's text, so a real transcript's content stays out of the log. `describedKB` is the size of the
    /// row's description, a stand-in for how much it holds.
    private static func report(_ phase: String, _ costs: RowCosts, rows: [ChatRow], label: String) {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var kinds: [String: (rows: Int, measures: Int, total: Double, worst: Double)] = [:]
        var slow: [(kind: String, kb: Int, worst: Double, count: Int, id: ChatRowID)] = []
        var unmapped = 0
        for (id, cost) in costs.byRow {
            guard let row = byID[id] else {
                unmapped += 1
                continue
            }
            let kind = rowKind(row)
            let old = kinds[kind] ?? (0, 0, 0, 0)
            kinds[kind] = (old.rows + 1, old.measures + cost.count, old.total + cost.total, max(old.worst, cost.worst))
            if cost.worst > 2 {
                slow.append((kind, String(describing: row.content).utf8.count / 1_024, cost.worst, cost.count, id))
            }
        }
        for (kind, cost) in kinds.sorted(by: { $0.value.total > $1.value.total }) {
            print(
                "PERF agy.mounted.rowkind scale=\(label) phase=\(phase) kind=\(kind) rows=\(cost.rows) "
                    + "measures=\(cost.measures) totalMs=\(String(format: "%.1f", cost.total)) "
                    + "meanMs=\(String(format: "%.2f", cost.total / Double(max(cost.measures, 1)))) "
                    + "worstMs=\(String(format: "%.1f", cost.worst))")
        }
        for row in slow.sorted(by: { $0.worst > $1.worst }).prefix(15) {
            print(
                "PERF agy.mounted.slowrow scale=\(label) phase=\(phase) kind=\(row.kind) describedKB=\(row.kb) "
                    + "worstMs=\(String(format: "%.1f", row.worst)) measures=\(row.count) id=\(row.id)")
        }
        let total = kinds.values.reduce(0) { $0 + $1.total }
        print(
            "PERF agy.mounted.rowcost scale=\(label) phase=\(phase) rowsMeasured=\(costs.byRow.count) "
                + "unmapped=\(unmapped) over2ms=\(slow.count) totalMeasureMs=\(String(format: "%.1f", total))")
    }

    private static func run(data: Data, builder: AgySyntheticTranscript, label: String) async throws {
        var builder = builder
        let files = VirtualHostFiles()
        await files.write(data, at: path)
        let engine = ChatConversationEngine(
            reference: ConversationReference(program: .agy, sessionID: id),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .agy, conversationID: id),
            files: files.hostFiles(), cache: VolatileChatTranscriptCache(), adapter: .agy)
        let context = ChatProjectionContext(activity: .working)
        var mounted = try mount()
        defer { mounted.window.isHidden = true }
        let probe = FrameProbe()
        probe.start()
        defer { probe.stop() }
        _ = await probe.nextFrame()
        probe.resetGaps()

        let openCosts = RowCosts(), olderCosts = RowCosts(), scrollCosts = RowCosts()
        defer { ChatHostingCell.measureObserver = nil }

        // Open: tap to first drawn frame.
        ChatHostingCell.measureObserver = { openCosts.note($0, $1) }
        let openStart = CACurrentMediaTime()
        var snapshot = await engine.open(directories: ["/home/dev/proj"], context: context)
        let openApply = await show(snapshot, on: &mounted)
        let openFrame = ms(openStart, await probe.nextFrame())
        let openStall = probe.longestGapMs
        #expect(!mounted.controller.timeline.visibleCells.isEmpty, "the opened Chat shows no cells (\(label))")

        // Following the tail.
        probe.resetGaps()
        var followFrame = Stats(), followApply = Stats()
        var tailSeen = 0
        for chunk in builder.tail(steps: appendCount) {
            await files.append(chunk, to: path)
            let start = CACurrentMediaTime()
            snapshot = await engine.poll(context: context)
            followApply.add(await show(snapshot, on: &mounted))
            followFrame.add(ms(start, await probe.nextFrame()))
            if tailSeen < appendCount, tailIsVisible(snapshot, in: mounted) { tailSeen += 1 }
        }
        let followStall = probe.longestGapMs, followHitches = probe.hitches, followFrames = probe.frames

        // Scroll back: load older history, then go to the top.
        ChatHostingCell.measureObserver = { olderCosts.note($0, $1) }
        let olderStart = CACurrentMediaTime()
        var pages = 0
        repeat {
            snapshot = await engine.loadOlder(context: context, automatic: false)
            pages += 1
        } while snapshot.older == .loading && pages < 400
        for _ in 0..<3 {
            snapshot = await engine.loadOlder(context: context, automatic: false)
            while snapshot.older == .loading, pages < 400 {
                snapshot = await engine.loadOlder(context: context, automatic: false)
                pages += 1
            }
        }
        let olderApply = await show(snapshot, on: &mounted)
        let olderFrame = ms(olderStart, await probe.nextFrame())
        let entriesLoaded = snapshot.transcript.entries.count

        let timeline = mounted.controller.timeline
        ChatHostingCell.measureObserver = { scrollCosts.note($0, $1) }
        probe.resetGaps()
        var scrollStep = Stats()
        let travel = max(0, timeline.contentSize.height - timeline.bounds.height)
        for step in stride(from: 40, through: 0, by: -1) {
            let start = CACurrentMediaTime()
            timeline.setContentOffset(CGPoint(x: 0, y: travel * Double(step) / 40), animated: false)
            mounted.window.layoutIfNeeded()
            scrollStep.add(ms(start))
            _ = await probe.nextFrame()
        }
        let scrollStall = probe.longestGapMs, scrollHitches = probe.hitches
        ChatHostingCell.measureObserver = nil

        // Appends while scrolled up: the visible rows must hold still.
        let anchor = firstVisible(mounted)
        probe.resetGaps()
        var upFrame = Stats(), upApply = Stats()
        var anchorMoves = 0
        for chunk in builder.tail(steps: appendCount) {
            await files.append(chunk, to: path)
            let start = CACurrentMediaTime()
            snapshot = await engine.poll(context: context)
            upApply.add(await show(snapshot, on: &mounted))
            upFrame.add(ms(start, await probe.nextFrame()))
            if let anchor, let now = firstVisible(mounted), now.path != anchor.path || abs(now.y - anchor.y) > 1 {
                anchorMoves += 1
            }
        }
        let upStall = probe.longestGapMs, upHitches = probe.hitches

        let rows = mounted.model.state.rows
        report("open", openCosts, rows: rows, label: label)
        report("older", olderCosts, rows: rows, label: label)
        report("scroll", scrollCosts, rows: rows, label: label)
        print(
            "PERF agy.mounted scale=\(label) fileMB=\(String(format: "%.1f", Double(data.count) / 1_048_576)) "
                + "openToFrameMs=\(String(format: "%.1f", openFrame)) openApplyMs=\(String(format: "%.1f", openApply)) "
                + "openLongestMainGapMs=\(String(format: "%.1f", openStall))")
        print(
            "PERF agy.mounted.follow scale=\(label) appends=\(appendCount) tailVisible=\(tailSeen) "
                + "\(followFrame.line("toFrameMs")) \(followApply.line("applyMs")) "
                + "longestMainGapMs=\(String(format: "%.1f", followStall)) hitches=\(followHitches) frames=\(followFrames)")
        print(
            "PERF agy.mounted.older scale=\(label) entries=\(entriesLoaded) pages=\(pages) "
                + "toFrameMs=\(String(format: "%.1f", olderFrame)) applyMs=\(String(format: "%.1f", olderApply)) "
                + "contentPt=\(Int(timeline.contentSize.height)) \(scrollStep.line("scrollStepMs")) "
                + "scrollLongestMainGapMs=\(String(format: "%.1f", scrollStall)) scrollHitches=\(scrollHitches)")
        print(
            "PERF agy.mounted.scrolledUp scale=\(label) appends=\(appendCount) anchorMoves=\(anchorMoves) "
                + "\(upFrame.line("toFrameMs")) \(upApply.line("applyMs")) "
                + "longestMainGapMs=\(String(format: "%.1f", upStall)) hitches=\(upHitches)")

        #expect(tailSeen == appendCount, "the newest step was visible after \(tailSeen) of \(appendCount) appends (\(label))")
        #expect(anchorMoves == 0, "the rows on screen moved on \(anchorMoves) of \(appendCount) appends while scrolled up (\(label))")
        #expect(followStall < 100, "following the tail blocked the main thread for \(followStall) ms (\(label))")
        #expect(upStall < 100, "appends while scrolled up blocked the main thread for \(upStall) ms (\(label))")
        #expect(followFrame.p95 < 100, "p95 append-to-frame \(followFrame.p95) ms while following (\(label))")
        #expect(upFrame.p95 < 100, "p95 append-to-frame \(upFrame.p95) ms while scrolled up (\(label))")
    }

    @Test func aLongAntigravityChatAppendsToADrawnFrameAtOneAndTenTimes() async throws {
        for (label, steps) in [("1x", 13_565), ("10x", 135_650)] {
            var builder = AgySyntheticTranscript()
            let data = builder.conversation(steps: steps)
            try await Self.run(data: data, builder: builder, label: label)
        }
    }

    @Test func theRealTranscriptAppendsToADrawnFrame() async throws {
        guard let path = ProcessInfo.processInfo.environment["HEELER_AGY_TRANSCRIPT"] else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        var builder = AgySyntheticTranscript()
        builder.index = data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        try await Self.run(data: data, builder: builder, label: "real")
    }
}
#endif
