#if DEBUG
import Darwin
import Foundation
import QuartzCore
import SwiftUI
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
    @MainActor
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
        // A real append can amend an entry already shown (a result for a call), so the newest entry and row may stay as
        // they were; each poll reading to the byte written is the per-append check, and most appends must show.
        #expect(followPolls.unchangedPolls * 4 <= appendCount, "\(followPolls.unchangedPolls) of \(appendCount) appends left the newest entry and row as they were while following (\(label))")
        #expect(upPolls.unchangedPolls * 4 <= appendCount, "\(upPolls.unchangedPolls) of \(appendCount) appends left the newest entry and row as they were while scrolled up (\(label))")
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

    // MARK: Whole surface with a swarm

    private enum Soak {
        static let root = "/home/dev/.gemini/antigravity-cli"
        static let coordinator = "48193a76-cd29-4463-9c08-1cf07508f016"
        static let memberCount = 7

        static func brain(_ id: String) -> String { "\(root)/brain/\(id)" }
        static var transcript: String { "\(brain(coordinator))/.system_generated/logs/transcript_full.jsonl" }
        static var swarm: String { "\(brain(coordinator))/.system_generated/swarm" }
        static func memberID(_ index: Int) -> String { String(format: "7000000%d-1111-4000-8000-000000000001", index) }
        static func member(_ index: Int) -> String { "\(brain(memberID(index)))/.system_generated/logs/transcript.jsonl" }
        /// The coordinator's own compact transcript, which the roster lists it as a member of.
        static var coordinatorCompact: String { "\(brain(coordinator))/.system_generated/logs/transcript.jsonl" }

        static func category(_ path: String) -> String {
            if path.hasSuffix("/swarm/board.jsonl") { return "board" }
            if path.hasSuffix("/swarm/members.json") { return "roster" }
            if path.hasSuffix("/swarm/view.json") { return "view" }
            if path.hasSuffix("/logs/transcript_full.jsonl") { return path.contains(coordinator) ? "transcript" : "memberFull" }
            if path.hasSuffix("/logs/transcript.jsonl") { return "member" }
            if path.contains("/tasks/") { return "task" }
            return "other"
        }

        static var roster: String {
            let members = (0..<memberCount).map { index in
                #""worker-\#(index)": {"conversation_id": "\#(memberID(index))", "role": "worker", "phase": "WORKING", "wake_mode": "mentions", "last_read_seq": 1, "killed": false}"#
            }.joined(separator: ",\n")
            return """
                {"title": "Soak Swarm", "members": {
                "coordinator": {"conversation_id": "\(coordinator)", "role": "coordinator", "phase": "WAITING", "wake_mode": "anything", "killed": false},
                \(members)}}
                """
        }

        /// A planner call that sends `sleep 600` to the background and the result that says it runs, as two steps from
        /// `index`, dated from `clock`.
        static func launchedCommand(at index: Int, clock: Date) -> String {
            let conversation = coordinator
            let steps = [
                AgyToolActivityTests.step(
                    0, "MODEL", "PLANNER_RESPONSE", calls: ["run_command": .object(["CommandLine": .string("sleep 600")])]),
                AgyToolActivityTests.step(
                    0, "MODEL", "GENERIC", status: "RUNNING",
                    content: AgyToolActivityTests.background(conversation, task: index + 1, "sleep 600")),
            ]
            let stamped = steps.enumerated().map { offset, step -> JSONValue in
                guard case .object(var fields) = step else { return step }
                fields["step_index"] = .number(Double(index + offset))
                fields["created_at"] = .string(
                    clock.addingTimeInterval(Double(offset + 1) * 4).formatted(Date.ISO8601FormatStyle()))
                return .object(fields)
            }
            return AgyToolActivityTests.jsonl(stamped)
        }

        static func post(_ seq: Int, bytes: Int) -> String {
            let fields: [String: Any] = [
                "seq": seq, "agent": "worker-\(seq % memberCount)", "time": "2026-11-18 11:57:\(String(format: "%02d", seq % 60))",
                "text": "@coordinator " + SwarmPerfFixture.body(bytes: bytes, seed: seq, citing: seq > 1 ? seq - 1 : nil),
            ]
            let data = (try? JSONSerialization.data(withJSONObject: fields)) ?? Data()
            return String(decoding: data, as: UTF8.self) + "\n"
        }
    }

    /// What the agent and its swarm write while the Chat is open, off the main actor so the measured main actor sees
    /// only the Chat's own work. A coordinator step every half second, alternating a planner call with its result,
    /// and on each fourth tick a board post and a planner/result pair for one member.
    private actor SwarmProducer {
        private let files: VirtualHostFiles
        private var coordinator: AgySyntheticTranscript
        private var members: [AgySyntheticTranscript]
        private(set) var lastPostSeq: Int
        private let postBytes: Int
        private var ticks = 0
        private(set) var coordinatorSteps = 0
        private(set) var posts = 0
        private(set) var membersWritten: Set<Int> = []

        init(
            files: VirtualHostFiles, coordinator: AgySyntheticTranscript, members: [AgySyntheticTranscript], seq: Int,
            postBytes: Int
        ) {
            self.files = files
            self.coordinator = coordinator
            self.members = members
            self.lastPostSeq = seq
            self.postBytes = postBytes
        }

        func run() async {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                await step()
            }
        }

        private func step() async {
            ticks += 1
            let line = ticks.isMultiple(of: 2) ? coordinator.result() : coordinator.plannerWithCall().line
            await files.append(line, to: Soak.transcript)
            coordinatorSteps += 1
            guard ticks.isMultiple(of: 4) else { return }
            lastPostSeq += 1
            posts += 1
            await files.append(Soak.post(lastPostSeq, bytes: postBytes), to: Soak.swarm + "/board.jsonl")
            let index = (ticks / 4) % Soak.memberCount
            await files.append(members[index].plannerWithCall().line, to: Soak.member(index))
            await files.append(members[index].result(), to: Soak.member(index))
            membersWritten.insert(index)
        }
    }

    private struct AgyChatMount: View {
        let store: ConsoleStore
        let selected: ConsoleAgent.ID
        let host: Host
        let settings: TerminalSettings
        let handoff = TerminalKeyboardHandoff()
        let inset = TerminalKeyboardInset()

        var body: some View {
            if let row = store.detailAgent(for: selected) {
                AgentChatSurfaceView(
                    agent: row, program: .agy, console: store, terminal: settings, hosts: [host],
                    session: store.composerSession(for: row), keyboardHandoff: handoff, keyboardInset: inset,
                    isOnStage: { true }, onSwitch: { _ in }, onClosed: {}, canOpenTerminal: false,
                    isOpeningTerminal: false, openTerminal: {}, showChanges: nil, workspaceDrawer: nil,
                    selectSurface: { _ in })
                    .id(ConsoleDetailIdentity(shown: .agent(row.id), opening: 1))
            }
        }
    }

    /// The process footprint in MB as it stands, or NaN with a recorded issue where the reading is unavailable.
    private static func rawFootprintMB() -> Double {
        #if targetEnvironment(simulator)
            guard let sample = try? ProcessMemorySample.current() else {
                Issue.record("The process footprint could not be read")
                return .nan
            }
            return Double(sample.footprintBytes) / 1_048_576
        #else
            Issue.record("The footprint is only measured on the Simulator")
            return .nan
        #endif
    }

    /// The footprint after the allocator returned its free pages, which is what stays held.
    /// Commands the Chat lists as running, from the projection and from the rows the strip shows; the staleness of a
    /// row is not read, because the synthetic transcript's clock is fixed.
    private static func runningCommands(_ chat: AgentChatStore) -> Int {
        let projected = chat.conversation.transcript.backgroundWork.filter { $0.kind == .command && $0.state == .running }
        let listed = chat.backgroundWork.rows.filter { $0.item.kind == .command && $0.isRunning }
        return min(projected.count, listed.count)
    }

    private static func footprintMB() -> Double {
        malloc_zone_pressure_relief(nil, 0)
        return rawFootprintMB()
    }

    private func waitFor(_ what: String, seconds: Int = 30, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<(seconds * 100) {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for \(what)")
    }

    /// The Host's files for a swarm: the 13.5k-step transcript, a roster, a board of 285 x scale posts and a transcript
    /// of 600 x scale steps for each of the seven members. Scale 10 keeps the board under its 8 MiB ceiling.
    private static func swarmFiles(scale: Int) async -> (
        files: VirtualHostFiles, coordinator: AgySyntheticTranscript, members: [AgySyntheticTranscript],
        postBytes: Int, initialPosts: Int
    ) {
        let files = VirtualHostFiles(home: "/home/dev")
        var coordinator = AgySyntheticTranscript()
        var transcript = coordinator.conversation(steps: 13_565)
        transcript.append(Data(Soak.launchedCommand(at: coordinator.index, clock: coordinator.clock).utf8))
        coordinator.index += 2
        coordinator.clock.addTimeInterval(8)
        await files.write(transcript, at: Soak.transcript)
        await files.write(Soak.roster, at: Soak.swarm + "/members.json")
        let postBytes = scale > 1 ? 2_500 : 8_000
        let initialPosts = 285 * scale
        await files.write((1...initialPosts).map { Soak.post($0, bytes: postBytes) }.joined(), at: Soak.swarm + "/board.jsonl")
        if scale >= 10 {
            // the user's coordinator has a 24 MB compact transcript of its own: over the member follower's first-sight limit.
            var own = AgySyntheticTranscript()
            await files.write(own.conversation(steps: 10_000), at: Soak.coordinatorCompact)
        }
        var members: [AgySyntheticTranscript] = []
        for index in 0..<Soak.memberCount {
            var transcript = AgySyntheticTranscript()
            await files.write(transcript.conversation(steps: 600 * scale), at: Soak.member(index))
            members.append(transcript)
        }
        return (files, coordinator, members, postBytes, initialPosts)
    }

    /// The same producer and files with no Chat open, for the footprint the producer and the virtual files cost alone.
    private func producerOnly(scale: Int, seconds: Int) async {
        let (files, coordinator, members, postBytes, initialPosts) = await Self.swarmFiles(scale: scale)
        let heartbeat = Heartbeat()
        heartbeat.start()
        defer { heartbeat.stop() }
        let producer = SwarmProducer(
            files: files, coordinator: coordinator, members: members, seq: initialPosts, postBytes: postBytes)
        let baseline = Self.footprintMB()
        print("PERF agy.soak.producerOnly scale=x\(scale) t=0s footprintMB=\(String(format: "%.1f", baseline)) setupBaseline=true")
        _ = await files.drainReturnedBytes()
        let producing = Task { await producer.run() }
        for sample in 1...(seconds / 10) {
            try? await Task.sleep(for: .seconds(10))
            let footprint = Self.footprintMB()
            let steps = await producer.coordinatorSteps
            let posts = await producer.posts
            print(
                "PERF agy.soak.producerOnly scale=x\(scale) t=\(sample * 10)s footprintMB=\(String(format: "%.1f", footprint)) "
                    + "growthFromBaselineMB=\(String(format: "%.1f", footprint - baseline)) produced=\(steps)steps/\(posts)posts "
                    + "mainActorStallMs=\(String(format: "%.1f", heartbeat.longestStallMs))")
            heartbeat.reset()
        }
        producing.cancel()
        await producing.value
    }

    /// The real Chat surface for an Antigravity agent, through a `ConsoleStore` over virtual Host files, with a swarm
    /// (roster, board, member transcripts) on the Host and a producer writing to it for `seconds`. Prints a sample
    /// every ten seconds: footprint, the longest main-actor stall and display-link gap, and the bytes each kind of
    /// file returned. `scale` multiplies the swarm; the transcript is the 13.5k-step shape. With `sheetOpen`, the
    /// swarm sheet's content is mounted beside the surface in a second window.
    private func soak(scale: Int, sheetOpen: Bool, seconds: Int) async throws {
        let label = "x\(scale)\(sheetOpen ? "-sheet" : "")"
        let (files, coordinator, members, postBytes, initialPosts) = await Self.swarmFiles(scale: scale)

        let host = Host(address: "tui.example", username: "dev", serverKind: .herdrTUI)
        let info = AgentInfo(
            agentStatus: .working, focused: false, paneID: "w1:p1", revision: 1, tabID: "w1:t1", terminalID: "term-1",
            workspaceID: "w1", agent: ChatProgram.agy.rawValue,
            agentSession: AgentSessionInfo(
                agent: ChatProgram.agy.rawValue, kind: .id, source: "herdr:antigravity_cli", value: Soak.coordinator),
            cwd: "/home/dev/proj", terminalTitleStripped: "~/h/d/proj", title: "~/h/d/proj")
        let transport = ScriptedTransport(snapshot: .fixture(agents: [info]))
        await transport.scriptChat(files: files.hostFiles(), agent: Agent(info))
        let store = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10), chatPrefetchRetryDelay: .milliseconds(20),
            chatCache: VolatileChatTranscriptCache(),
            makeSession: { _, subscriptions in
                EventsSession(
                    subscriptions: subscriptions, connect: { transport },
                    reconnectPolicy: ReconnectPolicy(initialDelay: .milliseconds(10), multiplier: 2, maxDelay: .milliseconds(50)),
                    keepalive: nil)
            })
        store.setHosts([host])
        defer { store.setHosts([]) }
        await store.resume()
        await waitFor("the agy row") { !store.agents.isEmpty }
        await store.resolveHostPlatform(host.id)
        await waitFor("the platform") { store.hostPlatforms[host.id] != nil }
        let row = try #require(store.agents.first)
        let chat = try #require(store.chatStore(for: row, program: .agy))

        let suite = "agy-soak-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(
            themes: .init(defaults: defaults), zoom: .init(defaults: defaults), fonts: .init(defaults: defaults),
            snippets: .init(defaults: defaults))
        let probe = FrameProbe()
        probe.start()
        defer { probe.stop() }
        let heartbeat = Heartbeat()
        heartbeat.start()
        defer { heartbeat.stop() }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var sheetWindow: UIWindow?
        func unmount() {
            window.isHidden = true
            window.rootViewController = nil
            sheetWindow?.isHidden = true
            sheetWindow?.rootViewController = nil
        }
        defer { unmount() }

        let openStart = CACurrentMediaTime()
        window.rootViewController = UIHostingController(
            rootView: AgyChatMount(store: store, selected: row.id, host: host, settings: settings))
        window.isHidden = false
        await waitFor("the surface to show the Chat", seconds: 60) { chat.hasBeenShown }
        await waitFor("the Chat to follow the coordinator's transcript live", seconds: 60) { Self.isLive(chat, following: Soak.transcript) }
        await waitFor("the transcript to load") { !chat.conversation.transcript.entries.isEmpty }
        await waitFor("the swarm") { chat.agySwarm != nil }
        print(
            "PERF agy.soak.open scale=\(label) toLiveMs=\(String(format: "%.0f", Self.ms(openStart))) "
                + "mainActorStallMs=\(String(format: "%.1f", heartbeat.longestStallMs)) "
                + "frameGapMs=\(String(format: "%.1f", probe.longestGapMs)) hitches=\(probe.hitches)")
        #expect(Self.isLive(chat, following: Soak.transcript), "the Chat never reached a live following state on the coordinator (\(label))")
        heartbeat.reset()
        probe.resetGaps()

        if sheetOpen {
            let second = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            second.rootViewController = UIHostingController(
                rootView: ConsoleSheetContent(ConsoleSheetPresentation(horizontalSizeClass: .compact)) {
                    ChatSwarmSheet(chat: chat, isHostConnected: true, sheetPresentation: $0)
                })
            second.isHidden = false
            sheetWindow = second
        }
        // The member followers read 256 KiB a call about once a second, so a backlog this size takes minutes by design.
        var memberSizes: [String: UInt64] = [:]
        for index in 0..<Soak.memberCount {
            memberSizes[Soak.member(index)] = (try await files.fileStatus(atPath: Soak.member(index)))?.size ?? 0
        }
        let memberBacklog = memberSizes.values.reduce(0, +)
        await settle(chat, files: files, seconds: max(120, Int(memberBacklog / (256 << 10)) + 90), readToEnd: memberSizes)

        let startOffset = chat.conversation.readOffset
        let baselineEnd = (try await files.fileStatus(atPath: Soak.transcript))?.size ?? 0
        #expect(startOffset == baselineEnd, "the baseline read \(startOffset) of \(baselineEnd) bytes of the coordinator (\(label))")
        let startEntryOffset = chat.conversation.transcript.entries.last?.sourceOffset
        let startRevision = chat.agySwarm?.boardRevision ?? 0
        let startKnownPosts = chat.agySwarm?.knownPostSeqs.contains(initialPosts) ?? false
        #expect(startKnownPosts, "the board never caught up to its \(initialPosts) starting posts (\(label))")
        var baselineMemberSizes: [Int: UInt64] = [:]
        for index in 0..<Soak.memberCount {
            baselineMemberSizes[index] = (try await files.fileStatus(atPath: Soak.member(index)))?.size ?? 0
            let end = await files.returnedEnd(of: Soak.member(index))
            #expect(end >= baselineMemberSizes[index, default: 0], "member \(index) was not read to its end at the baseline (\(label))")
        }
        let runningAtBaseline = Self.runningCommands(chat)
        #expect(runningAtBaseline == 1, "\(runningAtBaseline) background commands running at the baseline, one was launched (\(label))")
        let baseline = Self.footprintMB()
        print("PERF agy.soak.baseline scale=\(label) footprintMB=\(String(format: "%.1f", baseline)) readOffset=\(startOffset)")
        let producer = SwarmProducer(
            files: files, coordinator: coordinator, members: members, seq: initialPosts, postBytes: postBytes)
        _ = await files.drainReturnedBytes()
        let producing = Task { await producer.run() }
        heartbeat.reset()
        probe.resetGaps()

        var samples: [(raw: Double, relieved: Double)] = []
        var worstStall = 0.0
        var memberBytes: [String: Int] = [:]
        var stattedPaths = Set<String>()
        for sample in 1...(seconds / 10) {
            try await Task.sleep(for: .seconds(10))
            let raw = Self.rawFootprintMB()
            let relieved = Self.footprintMB()
            samples.append((raw, relieved))
            worstStall = max(worstStall, heartbeat.longestStallMs)
            var kinds: [String: Int] = [:]
            for (path, bytes) in await files.drainReturnedBytes() {
                kinds[Soak.category(path), default: 0] += bytes
                if Soak.category(path) == "member" { memberBytes[path, default: 0] += bytes }
            }
            let returned = kinds.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value / 1_024)KB" }.joined(separator: ",")
            stattedPaths.formUnion(await files.statuses)
            await files.clearRecords()
            let steps = await producer.coordinatorSteps
            let posts = await producer.posts
            print(
                "PERF agy.soak scale=\(label) t=\(sample * 10)s footprintRawMB=\(String(format: "%.1f", raw)) "
                    + "footprintReliefMB=\(String(format: "%.1f", relieved)) "
                    + "growthFromBaselineMB=\(String(format: "%.1f", relieved - baseline)) "
                    + "mainActorStallMs=\(String(format: "%.1f", heartbeat.longestStallMs)) "
                    + "frameGapMs=\(String(format: "%.1f", probe.longestGapMs)) hitches=\(probe.hitches) "
                    + "entries=\(chat.conversation.transcript.entries.count) boardPosts=\(chat.agySwarm?.postCount ?? 0) "
                    + "boardRevision=\(chat.agySwarm?.boardRevision ?? 0) readOffset=\(chat.conversation.readOffset) "
                    + "produced=\(steps)steps/\(posts)posts returned[\(returned)]")
            heartbeat.reset()
            probe.resetGaps()
        }
        producing.cancel()
        await producing.value
        let steps = await producer.coordinatorSteps
        let posts = await producer.posts
        let lastPostSeq = await producer.lastPostSeq
        let written = await producer.membersWritten
        let finalEnd = (try await files.fileStatus(atPath: Soak.transcript))?.size ?? 0
        await waitFor("the Chat to read every produced step", seconds: 30) { chat.conversation.readOffset == finalEnd }
        await waitFor("the board to show the last post", seconds: 30) {
            chat.agySwarm?.knownPostSeqs.contains(lastPostSeq) ?? false
        }
        for _ in 0..<300 {
            var caughtUp = true
            for index in written {
                let size = (try await files.fileStatus(atPath: Soak.member(index)))?.size ?? 0
                if await files.returnedEnd(of: Soak.member(index)) < size { caughtUp = false }
            }
            if caughtUp { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        for (path, bytes) in await files.drainReturnedBytes() where Soak.category(path) == "member" {
            memberBytes[path, default: 0] += bytes
        }

        let finalOffset = chat.conversation.readOffset
        let finalEntryOffset = chat.conversation.transcript.entries.last?.sourceOffset
        let finalRevision = chat.agySwarm?.boardRevision ?? 0
        let lastPostShown = chat.agySwarm?.knownPostSeqs.contains(lastPostSeq) ?? false
        let runningAtEnd = Self.runningCommands(chat)
        var behindMembers: [Int] = []
        for index in written.sorted() {
            let size = (try await files.fileStatus(atPath: Soak.member(index)))?.size ?? 0
            if await files.returnedEnd(of: Soak.member(index)) < size || size <= baselineMemberSizes[index, default: 0] {
                behindMembers.append(index)
            }
        }
        let stalledMembers = written.filter { memberBytes[Soak.member($0), default: 0] == 0 || behindMembers.contains($0) }
        let relievedSamples = samples.map(\.relieved)
        let first = relievedSamples.first ?? .nan
        let last = relievedSamples.last ?? .nan
        let beforeUnmount = Self.footprintMB()
        unmount()
        try await Task.sleep(for: .seconds(5))
        let afterUnmount = Self.footprintMB()
        chat.end()
        try await Task.sleep(for: .seconds(5))
        let afterForcedEnd = Self.footprintMB()
        func mb(_ value: Double) -> String { String(format: "%.1f", value) }
        print(
            "PERF agy.soak.recovery scale=\(label) beforeUnmountMB=\(mb(beforeUnmount)) "
                + "unmountedStoreHeldFiveSecondsMB=\(mb(afterUnmount)) "
                + "afterForcedEndOfAgentChatFiveSecondsMB=\(mb(afterForcedEnd))")
        print(
            "PERF agy.soak.summary scale=\(label) seconds=\(seconds) baselineMB=\(mb(baseline)) footprintFirstMB=\(mb(first)) "
                + "footprintLastMB=\(mb(last)) peakRawMB=\(mb(samples.map(\.raw).max() ?? .nan)) "
                + "worstMainActorStallMs=\(String(format: "%.1f", worstStall)) frameWaitTimeouts=\(probe.timeouts) "
                + "offsets=\(startOffset)->\(finalOffset) produced=\(steps)steps/\(posts)posts "
                + "membersWritten=\(written.count) membersReadSinceBaseline=\(written.count - stalledMembers.count)")
        #expect(steps > 0 && posts > 0, "the producer wrote nothing (\(label))")
        #expect(finalOffset == finalEnd && finalOffset > startOffset, "the Chat did not read to the end of the file (\(label))")
        #expect(finalEntryOffset != startEntryOffset, "the newest entry never moved on from the baseline (\(label))")
        #expect(finalRevision > startRevision && lastPostShown, "the swarm board never showed the last of \(posts) new posts (\(label))")
        #expect(runningAtEnd == 1, "\(runningAtEnd) background commands running at the end, one was launched and never ended (\(label))")
        #expect(stalledMembers.isEmpty, "\(stalledMembers.count) written members were never read again (\(label))")
        if scale >= 10 {
            let considered = stattedPaths.contains(Soak.coordinatorCompact)
            let ownRead = await files.returnedEnd(of: Soak.coordinatorCompact)
            let ownSize = (try await files.fileStatus(atPath: Soak.coordinatorCompact))?.size ?? 0
            print(
                "PERF agy.soak.selffollow scale=\(label) coordinatorCompactMB=\(ownSize / 1_048_576) returnedEnd=\(ownRead) "
                    + "statted=\(considered) freshOpenOnly=true")
            #expect(considered, "the follower never looked at the coordinator's compact transcript, so zero bytes proves nothing (\(label))")
            #expect(ownSize > 16 << 20, "the coordinator's compact transcript is \(ownSize) bytes, not over the follower's limit")
            #expect(ownRead == 0, "the coordinator's own compact transcript was read to \(ownRead) of \(ownSize) bytes (\(label))")
        }
        #expect(worstStall < 250, "the main actor stalled \(worstStall) ms (\(label)); a 250 ms diagnostic bar")
        #expect(last - first < 40, "the footprint grew \(last - first) MB between \(first) and \(last) MB (\(label)); a 40 MB diagnostic bar")
        #expect(relievedSamples.allSatisfy { !$0.isNaN }, "a footprint reading was unavailable (\(label))")
    }

    /// HEELER_SOAK_SECONDS, at least ten so a sample is taken; three minutes otherwise.
    private static var soakSeconds: Int {
        max(10, ProcessInfo.processInfo.environment["HEELER_SOAK_SECONDS"].flatMap(Int.init) ?? 180)
    }

    private static func isLive(_ chat: AgentChatStore, following path: String) -> Bool {
        guard case .following(let followed) = chat.conversation.phase, followed == path else { return false }
        return !chat.conversation.isFromCache && chat.conversation.readFailure == nil
    }

    /// Waits until the Chat has stopped reading: the transcript offset, the board revision and the post count held,
    /// and the Host returned no more than a poll's anchor re-reads, for three seconds, so the opening backfill of the
    /// transcript, the board and every member is over before the baseline.
    private func settle(
        _ chat: AgentChatStore, files: VirtualHostFiles, seconds: Int, readToEnd targets: [String: UInt64] = [:]
    ) async {
        var last: (UInt64, Int, Int)?
        var steady = 0
        for _ in 0..<(seconds * 2) {
            let now = (chat.conversation.readOffset, chat.agySwarm?.boardRevision ?? 0, chat.agySwarm?.postCount ?? 0)
            let returned = await files.drainReturnedBytes().values.reduce(0, +)
            var atEnd = true
            for (path, size) in targets where await files.returnedEnd(of: path) < size { atEnd = false }
            steady = last.map { $0 == now } == true && returned < 32 << 10 && atEnd ? steady + 1 : 0
            if steady >= 6 { return }
            last = now
            try? await Task.sleep(for: .milliseconds(500))
        }
        Issue.record("The Chat was still reading after \(seconds) seconds")
    }

    @Test(.timeLimit(.minutes(20))) func aMountedAgyChatWithATenTimesSwarmHoldsItsFootprintAndFrameGapsForThreeMinutes() async throws {
        let seconds = Self.soakSeconds
        try await soak(scale: 10, sheetOpen: false, seconds: seconds)
    }

    @Test(.timeLimit(.minutes(20))) func aMountedAgyChatWithATenTimesSwarmAndItsSheetOpenHoldsItsFootprintAndFrameGaps() async throws {
        let seconds = Self.soakSeconds
        try await soak(scale: 10, sheetOpen: true, seconds: seconds)
    }

    @Test(.timeLimit(.minutes(8))) func theProducerAndVirtualFilesAloneAtTenTimesTheSwarmForComparison() async throws {
        let seconds = Self.soakSeconds
        await producerOnly(scale: 10, seconds: seconds)
    }

    @Test(.timeLimit(.minutes(4))) func aMountedAgyChatWithAOneTimesSwarmHoldsItsFootprintAndFrameGaps() async throws {
        try await soak(scale: 1, sheetOpen: false, seconds: 60)
    }
}
#endif

