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
        private var waiters: [CheckedContinuation<CFTimeInterval?, Never>] = []
        private var waiterIDs: [Int] = []
        private var waiterCount = 0
        /// Waits that ended after a second without a frame: failures, not samples.
        private(set) var timeouts = 0

        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            link?.invalidate()
            link = nil
            for waiter in waiters { waiter.resume(returning: nil) }
            waiters = []
            waiterIDs = []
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
            waiterIDs = []
            for waiter in ready { waiter.resume(returning: CACurrentMediaTime()) }
        }

        /// The time of the next frame, or nil after a second without one.
        func nextFrame() async -> CFTimeInterval? {
            await withCheckedContinuation { continuation in
                waiterCount += 1
                let mine = waiterCount
                waiters.append(continuation)
                waiterIDs.append(mine)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, let index = waiterIDs.firstIndex(of: mine) else { return }
                    waiterIDs.remove(at: index)
                    timeouts += 1
                    waiters.remove(at: index).resume(returning: nil)
                }
            }
        }
    }

    /// The longest the main actor went without running a 2 ms sleep: measured stall, apart from display-link gaps.
    @MainActor
    final class Heartbeat {
        private(set) var longestStallMs = 0.0
        private var running = false
        private var task: Task<Void, Never>?

        func start() {
            running = true
            longestStallMs = 0
            task = Task { @MainActor [weak self] in
                var last = CACurrentMediaTime()
                while let self, running {
                    try? await Task.sleep(for: .milliseconds(2))
                    let now = CACurrentMediaTime()
                    longestStallMs = max(longestStallMs, (now - last) * 1000 - 2)
                    last = now
                }
            }
        }

        func reset() { longestStallMs = 0 }

        func stop() {
            running = false
            task?.cancel()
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

    /// The newest row is on screen and drawn at the revision the model built.
    private static func tailShown(in mounted: Mounted) -> Bool {
        guard let last = mounted.model.state.rows.last else { return false }
        return mounted.controller.visibleRowIDs.contains(last.id)
            && mounted.controller.shownRevision(of: last.id) == last.revision
    }

    private static func firstVisible(_ mounted: Mounted) -> (id: ChatRowID, y: CGFloat)? {
        let controller = mounted.controller
        guard let id = controller.visibleRowIDs.first, let frame = controller.cellFrame(of: id) else { return nil }
        return (id, frame.minY - controller.timeline.contentOffset.y)
    }

    /// Whether each poll after an append reached the byte the append wrote, and moved the newest entry or its row on.
    private struct PollCheck {
        var shortPolls = 0
        var unchangedPolls = 0
        private var last: (offset: UInt64?, revision: Int?)?

        mutating func seed(_ snapshot: ChatConversationSnapshot, mounted: Mounted) {
            last = (snapshot.transcript.entries.last?.sourceOffset, mounted.model.state.rows.last?.revision)
        }

        mutating func note(_ snapshot: ChatConversationSnapshot, expectedEnd: UInt64, mounted: Mounted) {
            if snapshot.readOffset != expectedEnd { shortPolls += 1 }
            let now = (snapshot.transcript.entries.last?.sourceOffset, mounted.model.state.rows.last?.revision)
            if let last, last.offset == now.0, last.revision == now.1 { unchangedPolls += 1 }
            last = now
        }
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

    /// A row's kind and the bytes of text it holds, from its typed content.
    private static func describe(_ row: ChatRow) -> (kind: String, bytes: Int) {
        switch row.content {
        case .user(let message): ("user", message.text.utf8.count)
        case .assistant(let source, _): ("assistant", source.utf8.count)
        case .reasoning(let reasoning): ("reasoning", reasoning.text.utf8.count)
        case .tool(let tool):
            (
                "tool",
                tool.title.utf8.count + (tool.subtitle?.utf8.count ?? 0) + (tool.note?.utf8.count ?? 0)
                    + (tool.preview?.text.utf8.count ?? 0)
            )
        case .toolGroup(let group): ("toolGroup", group.summary.utf8.count)
        case .plan: ("plan", 0)
        case .questions: ("questions", 0)
        case .notice: ("notice", 0)
        case .divider: ("divider", 0)
        case .pending: ("pending", 0)
        case .olderHistory: ("olderHistory", 0)
        case .turnHeader: ("turnHeader", 0)
        }
    }

    /// Prints what sizing or configuring cost by kind of row, and the rows that took over 2 ms, for one phase and the
    /// rows that phase ended with. Only kinds, byte counts and the row's place in the list, never a row's text or id,
    /// so a real transcript's content stays out of the log.
    private static func report(
        _ stage: String, _ phase: String, _ costs: RowCosts, rows: [ChatRow], label: String
    ) {
        var places: [ChatRowID: Int] = [:]
        for (index, row) in rows.enumerated() where places[row.id] == nil { places[row.id] = index }
        var kinds: [String: (rows: Int, calls: Int, total: Double, worst: Double)] = [:]
        var slow: [(kind: String, bytes: Int, worst: Double, calls: Int, place: Int)] = []
        var unmapped = 0
        for (id, cost) in costs.byRow {
            guard let place = places[id] else {
                unmapped += 1
                continue
            }
            let (kind, bytes) = describe(rows[place])
            let old = kinds[kind] ?? (0, 0, 0, 0)
            kinds[kind] = (old.rows + 1, old.calls + cost.count, old.total + cost.total, max(old.worst, cost.worst))
            if cost.worst > 2 { slow.append((kind, bytes, cost.worst, cost.count, place)) }
        }
        for (kind, cost) in kinds.sorted(by: { $0.value.total > $1.value.total }) {
            print(
                "PERF agy.mounted.rowkind scale=\(label) phase=\(phase) stage=\(stage) kind=\(kind) rows=\(cost.rows) "
                    + "calls=\(cost.calls) totalMs=\(String(format: "%.1f", cost.total)) "
                    + "meanMs=\(String(format: "%.2f", cost.total / Double(max(cost.calls, 1)))) "
                    + "worstMs=\(String(format: "%.1f", cost.worst))")
        }
        for row in slow.sorted(by: { $0.worst > $1.worst }).prefix(15) {
            print(
                "PERF agy.mounted.slowrow scale=\(label) phase=\(phase) stage=\(stage) kind=\(row.kind) "
                    + "textBytes=\(row.bytes) worstMs=\(String(format: "%.1f", row.worst)) calls=\(row.calls) "
                    + "place=\(row.place)of\(rows.count)")
        }
        let total = kinds.values.reduce(0) { $0 + $1.total }
        print(
            "PERF agy.mounted.rowcost scale=\(label) phase=\(phase) stage=\(stage) rowsTimed=\(costs.byRow.count) "
                + "unmapped=\(unmapped) over2ms=\(slow.count) totalMs=\(String(format: "%.1f", total))")
    }

    private static func run(data: Data, builder: AgySyntheticTranscript, label: String) async throws {
        var builder = builder
        let files = VirtualHostFiles()
        await files.write(data, at: path)
        let engine = ChatConversationEngine(
            reference: ConversationReference(program: .agy, sessionID: id),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .agy, conversationID: id),
            files: files.hostFiles(), cache: VolatileChatTranscriptCache(), adapter: .agy)
        let following = ChatProjectionContext(activity: .working, followsTail: true)
        let scrolledUp = ChatProjectionContext(activity: .working)
        // A short window, so the tail trim runs while the appends come in.
        await engine.setWindowLimit(count: 100, bytes: 4 << 20)
        var mounted = try mount()
        defer { mounted.window.isHidden = true }
        let probe = FrameProbe()
        probe.start()
        defer { probe.stop() }
        _ = await probe.nextFrame()
        probe.resetGaps()
        let heartbeat = Heartbeat()
        heartbeat.start()
        defer { heartbeat.stop() }

        let openCosts = RowCosts(), olderCosts = RowCosts(), scrollCosts = RowCosts()
        let openConfigures = RowCosts(), olderConfigures = RowCosts(), scrollConfigures = RowCosts()
        defer {
            ChatHostingCell.measureObserver = nil
            ChatHostingCell.configureObserver = nil
        }

        // Open: tap to first drawn frame.
        ChatHostingCell.measureObserver = { openCosts.note($0, $1) }
        ChatHostingCell.configureObserver = { openConfigures.note($0, $1) }
        let openStart = CACurrentMediaTime()
        var snapshot = await engine.open(directories: ["/home/dev/proj"], context: following)
        let openApply = await show(snapshot, on: &mounted)
        let openFrame = await probe.nextFrame().map { ms(openStart, $0) } ?? .nan
        let openStall = probe.longestGapMs, openMainStall = heartbeat.longestStallMs
        ChatHostingCell.measureObserver = nil
        ChatHostingCell.configureObserver = nil
        let openRows = mounted.model.state.rows
        let openWindowStart = snapshot.windowStart ?? 0
        #expect(!mounted.controller.timeline.visibleCells.isEmpty, "the opened Chat shows no cells (\(label))")

        // Following the tail: each append is timed to the first frame that shows the newest row at its new revision.
        probe.resetGaps()
        heartbeat.reset()
        var followFrame = Stats(), followApply = Stats()
        var tailSeen = 0
        var worstExtraFrames = 0
        var followPolls = PollCheck()
        followPolls.seed(snapshot, mounted: mounted)
        for chunk in builder.tail(steps: appendCount) {
            await files.append(chunk, to: path)
            let expectedEnd = await UInt64(files.contents(of: path)?.count ?? 0)
            let start = CACurrentMediaTime()
            snapshot = await engine.poll(context: following)
            followApply.add(await show(snapshot, on: &mounted))
            followPolls.note(snapshot, expectedEnd: expectedEnd, mounted: mounted)
            var frame = await probe.nextFrame()
            var extra = 0
            while frame != nil, !tailShown(in: mounted), extra < 30 {
                frame = await probe.nextFrame()
                extra += 1
            }
            if let frame, tailShown(in: mounted) { followFrame.add(ms(start, frame)) }
            worstExtraFrames = max(worstExtraFrames, extra)
            if tailShown(in: mounted) { tailSeen += 1 }
        }
        let followStall = probe.longestGapMs, followHitches = probe.hitches, followFrames = probe.frames
        let followMainStall = heartbeat.longestStallMs
        let followWindowStart = snapshot.windowStart ?? 0
        await engine.setWindowLimit(count: 2_000, bytes: 4 << 20)

        // Scroll back: load older history, then go to the top.
        ChatHostingCell.measureObserver = { olderCosts.note($0, $1) }
        ChatHostingCell.configureObserver = { olderConfigures.note($0, $1) }
        let olderStart = CACurrentMediaTime()
        var pages = 0
        repeat {
            snapshot = await engine.loadOlder(context: scrolledUp, automatic: false)
            pages += 1
        } while snapshot.older == .loading && pages < 400
        for _ in 0..<3 {
            snapshot = await engine.loadOlder(context: scrolledUp, automatic: false)
            while snapshot.older == .loading, pages < 400 {
                snapshot = await engine.loadOlder(context: scrolledUp, automatic: false)
                pages += 1
            }
        }
        let olderApply = await show(snapshot, on: &mounted)
        let olderFrame = await probe.nextFrame().map { ms(olderStart, $0) } ?? .nan
        let entriesLoaded = snapshot.transcript.entries.count
        ChatHostingCell.measureObserver = nil
        ChatHostingCell.configureObserver = nil
        let olderRows = mounted.model.state.rows

        let timeline = mounted.controller.timeline
        ChatHostingCell.measureObserver = { scrollCosts.note($0, $1) }
        ChatHostingCell.configureObserver = { scrollConfigures.note($0, $1) }
        probe.resetGaps()
        heartbeat.reset()
        var scrollStep = Stats()
        // As a finger does it, so the follow latch lets go.
        mounted.controller.scrollViewWillBeginDragging(timeline)
        let travel = max(0, timeline.contentSize.height - timeline.bounds.height)
        for step in stride(from: 40, through: 0, by: -1) {
            let start = CACurrentMediaTime()
            timeline.setContentOffset(CGPoint(x: 0, y: travel * Double(step) / 40), animated: false)
            mounted.window.layoutIfNeeded()
            scrollStep.add(ms(start))
            _ = await probe.nextFrame()
        }
        mounted.controller.scrollViewDidEndDragging(timeline, willDecelerate: false)
        let scrollStall = probe.longestGapMs, scrollHitches = probe.hitches
        let scrollMainStall = heartbeat.longestStallMs
        ChatHostingCell.measureObserver = nil
        ChatHostingCell.configureObserver = nil
        let scrollRows = mounted.model.state.rows
        #expect(!mounted.controller.isFollowing, "the list still follows the tail after the scroll back (\(label))")

        // Appends while scrolled up: the visible rows must hold still.
        let anchor = firstVisible(mounted)
        #expect(anchor != nil, "no row is on screen at the top of the scrolled-up list (\(label))")
        probe.resetGaps()
        heartbeat.reset()
        var upFrame = Stats(), upApply = Stats()
        var anchorMoves = 0
        var upPolls = PollCheck()
        upPolls.seed(snapshot, mounted: mounted)
        for chunk in builder.tail(steps: appendCount) {
            await files.append(chunk, to: path)
            let expectedEnd = await UInt64(files.contents(of: path)?.count ?? 0)
            let start = CACurrentMediaTime()
            snapshot = await engine.poll(context: scrolledUp)
            upApply.add(await show(snapshot, on: &mounted))
            upPolls.note(snapshot, expectedEnd: expectedEnd, mounted: mounted)
            if let frame = await probe.nextFrame() { upFrame.add(ms(start, frame)) }
            guard let anchor, let now = firstVisible(mounted), now.id == anchor.id, abs(now.y - anchor.y) <= 1 else {
                anchorMoves += 1
                continue
            }
        }
        let upStall = probe.longestGapMs, upHitches = probe.hitches, upMainStall = heartbeat.longestStallMs

        for (phase, measures, configures, rows) in [
            ("open", openCosts, openConfigures, openRows), ("older", olderCosts, olderConfigures, olderRows),
            ("scroll", scrollCosts, scrollConfigures, scrollRows),
        ] {
            report("measure", phase, measures, rows: rows, label: label)
            report("configure", phase, configures, rows: rows, label: label)
        }
        print(
            "PERF agy.mounted scale=\(label) fileMB=\(String(format: "%.1f", Double(data.count) / 1_048_576)) "
                + "openToFrameMs=\(String(format: "%.1f", openFrame)) openApplyMs=\(String(format: "%.1f", openApply)) "
                + "openLongestFrameGapMs=\(String(format: "%.1f", openStall)) "
                + "openMainActorStallMs=\(String(format: "%.1f", openMainStall))")
        print(
            "PERF agy.mounted.follow scale=\(label) appends=\(appendCount) tailVisible=\(tailSeen) "
                + "\(followFrame.line("toFrameMs")) \(followApply.line("applyMs")) "
                + "longestFrameGapMs=\(String(format: "%.1f", followStall)) mainActorStallMs=\(String(format: "%.1f", followMainStall)) "
                + "hitches=\(followHitches) frames=\(followFrames) worstExtraFramesToTail=\(worstExtraFrames) "
                + "windowStart=\(followWindowStart) windowStartAtOpen=\(openWindowStart) frameTimeoutsSoFar=\(probe.timeouts)")
        print(
            "PERF agy.mounted.older scale=\(label) entries=\(entriesLoaded) pages=\(pages) "
                + "toFrameMs=\(String(format: "%.1f", olderFrame)) applyMs=\(String(format: "%.1f", olderApply)) "
                + "contentPt=\(Int(timeline.contentSize.height)) \(scrollStep.line("scrollStepMs")) "
                + "scrollLongestFrameGapMs=\(String(format: "%.1f", scrollStall)) "
                + "scrollMainActorStallMs=\(String(format: "%.1f", scrollMainStall)) scrollHitches=\(scrollHitches)")
        print(
            "PERF agy.mounted.scrolledUp scale=\(label) appends=\(appendCount) anchorMoves=\(anchorMoves) "
                + "\(upFrame.line("toFrameMs")) \(upApply.line("applyMs")) "
                + "longestFrameGapMs=\(String(format: "%.1f", upStall)) mainActorStallMs=\(String(format: "%.1f", upMainStall)) "
                + "hitches=\(upHitches) frameTimeouts=\(probe.timeouts)")

        #expect(tailSeen == appendCount, "the newest step was visible after \(tailSeen) of \(appendCount) appends (\(label))")
        #expect(anchorMoves == 0, "the rows on screen moved on \(anchorMoves) of \(appendCount) appends while scrolled up (\(label))")
        #expect(followPolls.shortPolls == 0, "\(followPolls.shortPolls) polls while following read short of the file end (\(label))")
        #expect(upPolls.shortPolls == 0, "\(upPolls.shortPolls) polls while scrolled up read short of the file end (\(label))")
        #expect(followPolls.unchangedPolls == 0, "\(followPolls.unchangedPolls) appends left the newest entry and row as they were while following (\(label))")
        #expect(upPolls.unchangedPolls == 0, "\(upPolls.unchangedPolls) appends left the newest entry and row as they were while scrolled up (\(label))")
        #expect(probe.timeouts == 0, "\(probe.timeouts) waits for a frame ended after a second without one (\(label))")
        #expect(
            followWindowStart > openWindowStart,
            "the window start stayed at \(openWindowStart) while the appends came in, so the tail trim went untested (\(label))")
        #expect(followMainStall < 100, "following the tail stalled the main actor for \(followMainStall) ms (\(label))")
        #expect(upMainStall < 100, "appends while scrolled up stalled the main actor for \(upMainStall) ms (\(label))")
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
