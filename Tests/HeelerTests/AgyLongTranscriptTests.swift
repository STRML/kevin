#if DEBUG
import Darwin
import Foundation
import Testing
import UIKit

@testable import Heeler

/// The Antigravity transcript behind the user's crashing tab has 13,565 steps in 32 MB, with records up to 196 KB. This
/// builds a synthetic one of that shape (never his text) at a quarter, half, one and two times that length, opens it
/// through the real engine, and appends 50 steps. It prints what each phase read, cost and held, and fails when any
/// of them grows with the file: the Chat of a long conversation may only cost what its window costs.
@MainActor
@Suite("Antigravity long transcript", .serialized)
struct AgyLongTranscriptTests {
    private static let fullSteps = 13_565
    private static let scales: [(label: String, steps: Int)] = [
        ("0.25", fullSteps / 4), ("0.5", fullSteps / 2), ("1", fullSteps), ("2", fullSteps * 2),
    ]
    private static let id = "00000000-0000-4000-8000-0000000000aa"
    private static let path = "/home/dev/.gemini/antigravity-cli/brain/\(id)/.system_generated/logs/transcript_full.jsonl"

    // MARK: Measuring

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }

    private static func footprintMB() -> Double {
        #if targetEnvironment(simulator)
            malloc_zone_pressure_relief(nil, 0)
            guard let sample = try? ProcessMemorySample.current() else { return 0 }
            return Double(sample.footprintBytes) / 1_048_576
        #else
            return 0
        #endif
    }

    private struct Run {
        var steps: Int
        var rows: Int
        var fileMB: Double
        var openRequestedMB: Double
        var openMs: Double
        var rowsMs: Double
        var entries: Int
        var openMB: Double
        var appendMeanMs: Double
        var appendWorstMs: Double
        var appendRequestedMB: Double
        var afterAppendsMB: Double
        var autoRequestedMB: Double
        var autoMs: Double
        var userRequestedMB: Double
        var userMs: Double
        var entriesAfterOlder: Int
        var afterOlderMB: Double
        var olderAppendMeanMs: Double
        var olderAppendWorstMs: Double
        var olderAppendRequestedMB: Double
        var releasedMB: Double
    }

    private struct AppendCost {
        var mean: Double
        var worst: Double
        var requestedMB: Double
        var pollMean: Double
        var rowsMean: Double
    }

    private static func loadOlder(
        _ engine: ChatConversationEngine, context: ChatProjectionContext, automatic: Bool
    ) async -> ChatConversationSnapshot {
        var snapshot = await engine.loadOlder(context: context, automatic: automatic)
        var pages = 1
        while snapshot.older == .loading, pages < 400 {
            snapshot = await engine.loadOlder(context: context, automatic: automatic)
            pages += 1
        }
        #expect(snapshot.older != .loading, "an older-history request was still loading after \(pages) pages")
        return snapshot
    }

    private static func appends(
        _ builder: inout AgySyntheticTranscript, files: VirtualHostFiles, engine: ChatConversationEngine,
        rowBuilder: ChatRowBuilder, context: ChatProjectionContext, revision: inout Int
    ) async -> (cost: AppendCost, last: ChatConversationSnapshot?) {
        var worst = 0.0
        var total = 0.0
        var pollTotal = 0.0
        var rowsTotal = 0.0
        var last: ChatConversationSnapshot?
        let readsBefore = await files.reads.count
        for chunk in builder.tail(steps: 50) {
            await files.append(chunk, to: path)
            let expectedEnd = await UInt64(files.contents(of: path)?.count ?? 0)
            let start = ContinuousClock.now
            let snapshot = await engine.poll(context: context)
            pollTotal += milliseconds(since: start)
            #expect(snapshot.readOffset == expectedEnd, "a poll read to \(snapshot.readOffset) of \(expectedEnd) bytes")
            #expect(snapshot.phase == .following(path: path))
            revision += 1
            let rowsStart = ContinuousClock.now
            _ = await rowBuilder.rows(for: ChatTimelineInput(entries: snapshot.transcript.entries, entriesRevision: revision))
            rowsTotal += milliseconds(since: rowsStart)
            let cost = milliseconds(since: start)
            worst = max(worst, cost)
            total += cost
            last = snapshot
        }
        let read = await files.reads.dropFirst(readsBefore).reduce(0) { $0 + $1.maxBytes }
        return (AppendCost(
            mean: total / 50, worst: worst, requestedMB: Double(read) / 1_048_576, pollMean: pollTotal / 50,
            rowsMean: rowsTotal / 50), last)
    }

    private static func run(steps: Int, label: String) async throws -> Run {
        var builder = AgySyntheticTranscript()
        let data = builder.conversation(steps: steps)
        return try await run(data: data, steps: steps, builder: builder, label: label)
    }

    private static func run(data: Data, steps: Int, builder: AgySyntheticTranscript, label: String) async throws -> Run {
        var builder = builder
        let files = VirtualHostFiles()
        await files.write(data, at: path)
        let baseline = footprintMB()
        var opened: ChatConversationSnapshot?
        var engine: ChatConversationEngine? = ChatConversationEngine(
            reference: ConversationReference(program: .agy, sessionID: id),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .agy, conversationID: id),
            files: files.hostFiles(), cache: VolatileChatTranscriptCache(), adapter: .agy)
        let context = ChatProjectionContext(activity: .idle)

        let openStart = ContinuousClock.now
        opened = await engine!.open(directories: ["/home/dev/proj"], context: context)
        let openMs = milliseconds(since: openStart)
        #expect(opened?.phase == .following(path: path), "the engine did not follow the transcript: \(String(describing: opened?.phase))")
        #expect(!(opened?.transcript.entries.isEmpty ?? true), "opening the transcript showed no entries")
        let openRead = await files.reads.reduce(0) { $0 + $1.maxBytes }
        var rowBuilder: ChatRowBuilder? = ChatRowBuilder()
        let rowsStart = ContinuousClock.now
        var rowCount = await rowBuilder!.rows(for: ChatTimelineInput(entries: opened!.transcript.entries, entriesRevision: 1)).count
        let rowsMs = milliseconds(since: rowsStart)
        let afterOpen = footprintMB()

        var revision = 1
        let first: AppendCost
        do {
            let result = await appends(
                &builder, files: files, engine: engine!, rowBuilder: rowBuilder!, context: context, revision: &revision)
            first = result.cost
            opened = result.last
        }
        let afterAppends = footprintMB()
        let entries = opened?.transcript.entries.count ?? 0

        var mark = await files.reads.count
        var phaseStart = ContinuousClock.now
        opened = await loadOlder(engine!, context: context, automatic: true)
        let autoMs = milliseconds(since: phaseStart)
        let autoRead = await files.reads.dropFirst(mark).reduce(0) { $0 + $1.maxBytes }
        mark = await files.reads.count
        phaseStart = ContinuousClock.now
        for _ in 0..<3 {
            opened = await loadOlder(engine!, context: context, automatic: false)
        }
        let userMs = milliseconds(since: phaseStart)
        let userRead = await files.reads.dropFirst(mark).reduce(0) { $0 + $1.maxBytes }
        revision += 1
        rowCount = await rowBuilder!.rows(for: ChatTimelineInput(entries: opened!.transcript.entries, entriesRevision: revision)).count
        let entriesAfterOlder = opened?.transcript.entries.count ?? 0
        let afterOlder = footprintMB()
        let older: AppendCost
        do {
            older = await appends(
                &builder, files: files, engine: engine!, rowBuilder: rowBuilder!, context: context, revision: &revision
            ).cost
        }
        engine = nil
        rowBuilder = nil
        opened = nil
        try await Task.sleep(for: .milliseconds(200))
        let released = footprintMB()
        let result = Run(
            steps: steps, rows: rowCount, fileMB: Double(data.count) / 1_048_576, openRequestedMB: Double(openRead) / 1_048_576,
            openMs: openMs, rowsMs: rowsMs, entries: entries, openMB: afterOpen - baseline, appendMeanMs: first.mean,
            appendWorstMs: first.worst, appendRequestedMB: first.requestedMB, afterAppendsMB: afterAppends - baseline,
            autoRequestedMB: Double(autoRead) / 1_048_576, autoMs: autoMs, userRequestedMB: Double(userRead) / 1_048_576, userMs: userMs,
            entriesAfterOlder: entriesAfterOlder, afterOlderMB: afterOlder - baseline, olderAppendMeanMs: older.mean,
            olderAppendWorstMs: older.worst, olderAppendRequestedMB: older.requestedMB, releasedMB: released - baseline)
        print(
            "TIMING agy.long scale=\(label) steps=\(steps) rows=\(result.rows) fileMB=\(result.fileMB) openRequestedMB=\(result.openRequestedMB) "
                + "openMs=\(result.openMs) rowsMs=\(result.rowsMs) entries=\(result.entries) appendMeanMs=\(result.appendMeanMs) "
                + "appendWorstMs=\(result.appendWorstMs) appendRequestedMB=\(result.appendRequestedMB)")
        print(
            "GROWTH agy.long scale=\(label) afterOpenMB=\(result.openMB) afterAppendsMB=\(result.afterAppendsMB) "
                + "afterOlderMB=\(result.afterOlderMB) afterReleaseMB=\(result.releasedMB)")
        print(
            "TIMING agy.long.older scale=\(label) autoRequestedMB=\(result.autoRequestedMB) autoMs=\(result.autoMs) "
                + "userRequestedMB=\(result.userRequestedMB) userMs=\(result.userMs) entries=\(result.entries)->\(result.entriesAfterOlder) "
                + "appendMeanMs=\(result.olderAppendMeanMs) appendWorstMs=\(result.olderAppendWorstMs) "
                + "appendRequestedMB=\(result.olderAppendRequestedMB)")
        return result
    }

    /// Reading back through a long conversation fills the window; the agent keeps appending meanwhile. An append
    /// must cost the same with 5,000 entries loaded as with 20,000, and the process must not hold more than a few
    /// kilobytes for each.
    @Test func appendsStayCheapAsOlderHistoryFillsTheWindow() async throws {
        var conversation = AgySyntheticTranscript()
        let data = conversation.conversation(steps: Self.fullSteps * 2)
        let files = VirtualHostFiles()
        await files.write(data, at: Self.path)
        let baseline = Self.footprintMB()
        let engine = ChatConversationEngine(
            reference: ConversationReference(program: .agy, sessionID: Self.id),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .agy, conversationID: Self.id),
            files: files.hostFiles(), cache: VolatileChatTranscriptCache(), adapter: .agy)
        let context = ChatProjectionContext(activity: .idle)
        var snapshot = await engine.open(directories: ["/home/dev/proj"], context: context)
        let rowBuilder = ChatRowBuilder()
        var revision = 1
        var arms: [(entries: Int, mean: Double, worst: Double, megabytes: Double)] = []
        for target in [5_000, 10_000, 20_000] {
            var requests = 0
            while snapshot.transcript.entries.count < target, snapshot.older != .reachedStart, requests < 400 {
                snapshot = await Self.loadOlder(engine, context: context, automatic: false)
                requests += 1
            }
            let entries = snapshot.transcript.entries.count
            let megabytes = Self.footprintMB() - baseline
            let cost = await Self.appends(
                &conversation, files: files, engine: engine, rowBuilder: rowBuilder, context: context, revision: &revision)
            snapshot = cost.last ?? snapshot
            print(
                "TIMING agy.window target=\(target) entries=\(entries) requests=\(requests) appendMeanMs=\(cost.cost.mean) "
                    + "pollMeanMs=\(cost.cost.pollMean) rowsMeanMs=\(cost.cost.rowsMean) "
                    + "appendWorstMs=\(cost.cost.worst) loadedMB=\(megabytes)")
            arms.append((entries, cost.cost.mean, cost.cost.worst, megabytes))
        }
        let first = try #require(arms.first)
        let last = try #require(arms.last)
        #expect(last.entries >= 15_000, "paging back loaded only \(last.entries) entries")
        #expect(
            last.mean <= first.mean * 3 + 30,
            "an append cost \(last.mean) ms with \(last.entries) entries loaded against \(first.mean) ms with \(first.entries)")
        #expect(
            last.megabytes <= Double(last.entries) * 20 / 1_024,
            "\(last.megabytes) MB held for \(last.entries) loaded entries")
    }

    /// `HEELER_AGY_TRANSCRIPT` names a copy of a real `transcript_full.jsonl` outside the repo; without it this
    /// test does nothing, and no real transcript is ever committed.
    @Test func aRealTranscriptCopyOpensAndFollowsWithinTheSameBounds() async throws {
        guard let path = ProcessInfo.processInfo.environment["HEELER_AGY_TRANSCRIPT"] else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let steps = data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        var builder = AgySyntheticTranscript()
        builder.index = steps
        let result = try await Self.run(data: data, steps: steps, builder: builder, label: "real")
        #expect(result.openRequestedMB <= 12, "opening a \(result.fileMB) MB transcript read \(result.openRequestedMB) MB")
        #expect(result.appendRequestedMB <= 12, "50 appends read \(result.appendRequestedMB) MB")
    }

    @Test func openingAndFollowingALongTranscriptCostsWhatItsWindowCostsAtEveryLength() async throws {
        var runs: [(label: String, run: Run)] = []
        for scale in Self.scales {
            runs.append((scale.label, try await Self.run(steps: scale.steps, label: scale.label)))
        }
        let small = try #require(runs.first).run
        let large = try #require(runs.last).run
        #expect(large.entriesAfterOlder > large.entries, "paging older history added no entries at x2")
        #expect(large.fileMB >= small.fileMB * 6, "the file grew \(small.fileMB) to \(large.fileMB) MB")
        for (label, run) in runs {
            #expect(run.openRequestedMB <= 12, "opening a \(run.fileMB) MB transcript (x\(label)) read \(run.openRequestedMB) MB")
            #expect(run.appendRequestedMB <= 12, "50 appends to x\(label) read \(run.appendRequestedMB) MB")
            #expect(run.autoRequestedMB <= 12, "the automatic older search at x\(label) read \(run.autoRequestedMB) MB")
            #expect(run.olderAppendRequestedMB <= 12, "50 appends over the loaded history at x\(label) read \(run.olderAppendRequestedMB) MB")
            let perEntryBefore = run.appendMeanMs / Double(max(run.entries, 1))
            let perEntryAfter = run.olderAppendMeanMs / Double(max(run.entriesAfterOlder, 1))
            #expect(
                perEntryAfter <= perEntryBefore * 2 + 0.05,
                "an append costs \(perEntryAfter) ms per entry over \(run.entriesAfterOlder) loaded entries at x\(label) against \(perEntryBefore) ms over \(run.entries)")
        }
        #expect(large.openMs <= small.openMs * 2.5 + 250, "open \(large.openMs) ms at x2 against \(small.openMs) ms at x0.25")
        #expect(large.appendMeanMs <= small.appendMeanMs * 2.5 + 40, "append \(large.appendMeanMs) ms at x2 against \(small.appendMeanMs) ms at x0.25")
        #expect(large.entries <= small.entries * 3 + 400, "\(large.entries) entries at x2 against \(small.entries) at x0.25")
        #expect(large.afterAppendsMB <= small.afterAppendsMB * 2 + 60, "\(large.afterAppendsMB) MB at x2 against \(small.afterAppendsMB) MB at x0.25")
    }

    // MARK: Mounted timeline

    @MainActor
    private final class FrameClock: NSObject {
        private var link: CADisplayLink?
        private var waiting: CheckedContinuation<Bool, Never>?
        private var ticket = 0

        /// Returns true at the next display-link callback, and false after a second without one.
        func next() async -> Bool {
            await withCheckedContinuation { continuation in
                ticket += 1
                let mine = ticket
                waiting = continuation
                let link = CADisplayLink(target: self, selector: #selector(tick))
                link.add(to: .main, forMode: .common)
                self.link = link
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, ticket == mine, waiting != nil else { return }
                    finish(ticked: false)
                }
            }
        }

        @objc private func tick() { finish(ticked: true) }

        private func finish(ticked: Bool) {
            link?.invalidate()
            link = nil
            let continuation = waiting
            waiting = nil
            continuation?.resume(returning: ticked)
        }
    }

    @MainActor
    private final class Heartbeat {
        var worstStallMs = 0.0
        var running = true

        func start() -> Task<Void, Never> {
            Task { @MainActor in
                var last = ContinuousClock.now
                while running {
                    try? await Task.sleep(for: .milliseconds(2))
                    let now = ContinuousClock.now
                    let elapsed = now - last
                    let gap = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
                    worstStallMs = max(worstStallMs, gap - 2)
                    last = now
                }
            }
        }
    }

    private struct MountedArm {
        var entries: Int
        var engineMeanMs: Double
        var mainMeanMs: Double
        var mainWorstMs: Double
        var frameMeanMs: Double
        var frameWorstMs: Double
        var worstStallMs: Double
        var worstFramesToExpected: Int
        var worstAnchorDriftPt: Double
        var readOffsetsMatched: Bool
        var expectedRowAlwaysShown: Bool
        var missedTicks: Int
        var liveStateAdvanced: Bool
    }

    /// 50 appends through the real engine and row builder into a `ChatTimelineController` in a window, synthetic
    /// and without the surface around it. Following, the newest row must be on screen, drawn at the revision just
    /// applied. Scrolled up, the row at the top must stay on screen where it was, while the live state (the last
    /// entry and its row) moves on. `frameMs` runs from the append to the first display-link callback that finds
    /// the expected row: a frame opportunity, not proof the frame was presented. A second without a callback is a
    /// failure, not a measurement.
    private static func mountedArm(following: Bool) async throws -> MountedArm {
        var builder = AgySyntheticTranscript()
        let data = builder.conversation(steps: 4_000)
        let files = VirtualHostFiles()
        await files.write(data, at: path)
        let engine = ChatConversationEngine(
            reference: ConversationReference(program: .agy, sessionID: id),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .agy, conversationID: id),
            files: files.hostFiles(), cache: VolatileChatTranscriptCache(), adapter: .agy)
        let context = ChatProjectionContext(activity: .idle, followsTail: following)
        var snapshot = await engine.open(directories: ["/home/dev/proj"], context: context)
        if !following {
            for _ in 0..<3 { snapshot = await loadOlder(engine, context: context, automatic: false) }
        }
        let rowBuilder = ChatRowBuilder()
        var revision = 1
        var rows = await rowBuilder.rows(for: ChatTimelineInput(entries: snapshot.transcript.entries, entriesRevision: revision))

        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        controller.apply(ChatTimelineState(generation: 1, revision: revision, rows: rows, isReady: true))
        window.layoutIfNeeded()
        let timeline = controller.timeline
        let clock = FrameClock()
        if following {
            controller.followLatest()
        } else {
            controller.scrollViewWillBeginDragging(timeline)
            timeline.setContentOffset(
                CGPoint(x: 0, y: max(0, timeline.contentSize.height - timeline.bounds.height) / 2), animated: false)
            controller.scrollViewDidEndDragging(timeline, willDecelerate: false)
        }
        var missedTicks = 0
        for _ in 0..<30 {
            window.layoutIfNeeded()
            if !(await clock.next()) { missedTicks += 1 }
        }
        let anchor = controller.visibleRowIDs.first
        let anchorTop = anchor.flatMap { controller.cellFrame(of: $0) }.map { $0.minY - timeline.contentOffset.y }
        #expect(controller.isFollowing == following, "the mounted list does not start \(following ? "following" : "scrolled up")")
        #expect(anchorTop != nil || following, "no row is on screen at the top of the scrolled-up list")

        let beat = Heartbeat()
        let heartbeat = beat.start()
        var engineTotal = 0.0
        var mainTotal = 0.0
        var mainWorst = 0.0
        var frameTotal = 0.0
        var frameWorst = 0.0
        var worstFrames = 0
        var worstDrift = 0.0
        var offsetsMatched = true
        var expectedShown = true
        let firstRow = rows.last
        let firstEntries = snapshot.transcript.entries.count
        for chunk in builder.tail(steps: 50) {
            await files.append(chunk, to: path)
            let expectedEnd = await UInt64(files.contents(of: path)?.count ?? 0)
            let start = ContinuousClock.now
            snapshot = await engine.poll(context: context)
            revision += 1
            rows = await rowBuilder.rows(for: ChatTimelineInput(entries: snapshot.transcript.entries, entriesRevision: revision))
            engineTotal += milliseconds(since: start)
            offsetsMatched = offsetsMatched && snapshot.readOffset == expectedEnd
            let applyStart = ContinuousClock.now
            controller.apply(ChatTimelineState(generation: 1, revision: revision, rows: rows, isReady: true))
            window.layoutIfNeeded()
            CATransaction.flush()
            let main = milliseconds(since: applyStart)
            mainTotal += main
            mainWorst = max(mainWorst, main)
            func expectedRowShown() -> Bool {
                if following {
                    guard let last = rows.last else { return false }
                    return controller.visibleRowIDs.contains(last.id) && controller.shownRevision(of: last.id) == last.revision
                }
                guard let anchor, let top = anchorTop, controller.visibleRowIDs.contains(anchor),
                    let now = controller.cellFrame(of: anchor)
                else { return false }
                let drift = abs(now.minY - timeline.contentOffset.y - top)
                worstDrift = max(worstDrift, drift)
                return drift <= 1
            }
            var frames = 0
            var shown = false
            while frames < 60 {
                guard await clock.next() else {
                    missedTicks += 1
                    break
                }
                frames += 1
                if expectedRowShown() {
                    shown = true
                    break
                }
                window.layoutIfNeeded()
            }
            let frame = milliseconds(since: start)
            frameTotal += frame
            frameWorst = max(frameWorst, frame)
            expectedShown = expectedShown && shown
            worstFrames = max(worstFrames, frames)
        }
        beat.running = false
        await heartbeat.value
        return MountedArm(
            entries: snapshot.transcript.entries.count, engineMeanMs: engineTotal / 50, mainMeanMs: mainTotal / 50,
            mainWorstMs: mainWorst, frameMeanMs: frameTotal / 50, frameWorstMs: frameWorst,
            worstStallMs: beat.worstStallMs, worstFramesToExpected: worstFrames, worstAnchorDriftPt: worstDrift,
            readOffsetsMatched: offsetsMatched, expectedRowAlwaysShown: expectedShown, missedTicks: missedTicks,
            liveStateAdvanced: snapshot.transcript.entries.count > firstEntries || rows.last?.revision != firstRow?.revision)
    }

    @Test func aMountedTimelineTakesFiftyAppendsWhileFollowingAndWhileScrolledUp() async throws {
        for following in [true, false] {
            let arm = try await Self.mountedArm(following: following)
            print(
                "PERF agy.mounted arm=\(following ? "following" : "scrolledUp") appends=50 entries=\(arm.entries) "
                    + "engineMeanMs=\(arm.engineMeanMs) mainMeanMs=\(arm.mainMeanMs) mainWorstMs=\(arm.mainWorstMs) "
                    + "frameMeanMs=\(arm.frameMeanMs) frameWorstMs=\(arm.frameWorstMs) worstMainStallMs=\(arm.worstStallMs) "
                    + "worstFramesToExpectedRow=\(arm.worstFramesToExpected) worstAnchorDriftPt=\(arm.worstAnchorDriftPt) "
                    + "controllerOnly=true synthetic=true frameOpportunityNotPresentation=true")
            let label = following ? "following" : "scrolled up"
            #expect(arm.readOffsetsMatched, "\(label): a poll stopped short of the file")
            #expect(arm.missedTicks == 0, "\(label): \(arm.missedTicks) waits ended without a display-link callback")
            #expect(arm.liveStateAdvanced, "\(label): the entries and rows did not move on over 50 appends")
            #expect(arm.expectedRowAlwaysShown, "\(label): the expected row was not on screen after an append")
            #expect(arm.worstAnchorDriftPt <= 1, "\(label): the row at the top moved \(arm.worstAnchorDriftPt) pt")
            #expect(arm.worstStallMs < 250, "\(label): the main actor stalled \(arm.worstStallMs) ms (a 250 ms diagnostic bar on a synthetic controller-only run, not the 16 ms device target)")
        }
    }
}
#endif
