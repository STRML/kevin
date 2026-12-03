#if DEBUG
import Darwin
import Foundation
import QuartzCore
import Testing
import UIKit

@testable import Heeler

/// the user's Kevin crashes in Chat mode on one Claude Code session (52 MB, records up to 1.3 MB with screenshots), never
/// in its terminal. HEELER_CLAUDE_TRANSCRIPT names a copy of that transcript outside the repo (never committed). This
/// opens it with its last records held back, mounts the timeline controller, then appends the held records one at a
/// time, as the live session does, timing each from the write to the next display-link frame, with footprint samples.
@MainActor
@Suite("Claude session mounted frame cost", .serialized)
struct ClaudeSessionFrameTests {
    private static let session = "d8b6eda1-b087-43a2-8fad-6fafeec9c31c"
    private static let path = "/home/dev/.claude/projects/-home-dev-proj/\(session).jsonl"
    private static let heldBack = 300

    @MainActor
    final class Frames: NSObject {
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private(set) var longestGapMs = 0.0
        private var waiters: [CheckedContinuation<CFTimeInterval, Never>] = []
        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        func stop() {
            link?.invalidate()
            for waiter in waiters { waiter.resume(returning: CACurrentMediaTime()) }
            waiters = []
        }
        func reset() { longestGapMs = 0; last = 0 }
        @objc private func tick(_ link: CADisplayLink) {
            if last > 0 { longestGapMs = max(longestGapMs, (link.timestamp - last) * 1000) }
            last = link.timestamp
            let ready = waiters
            waiters = []
            for waiter in ready { waiter.resume(returning: CACurrentMediaTime()) }
        }
        func next() async -> CFTimeInterval { await withCheckedContinuation { waiters.append($0) } }
    }

    /// What the process holds once the allocator hands back what it only caches, as the other soaks measure it.
    private static func footprintMB() -> Double {
        #if targetEnvironment(simulator)
            malloc_zone_pressure_relief(nil, 0)
            return rawFootprintMB()
        #else
            return 0
        #endif
    }

    private static func rawFootprintMB() -> Double {
        #if targetEnvironment(simulator)
            guard let sample = try? ProcessMemorySample.current() else {
                Issue.record("The process footprint could not be read, so no peak in this run is valid")
                return 0
            }
            return Double(sample.footprintBytes) / 1_048_576
        #else
            return 0
        #endif
    }

    private static func residentMB() -> Double {
        #if targetEnvironment(simulator)
            guard let sample = try? ProcessMemorySample.current() else { return 0 }
            return Double(sample.residentBytes) / 1_048_576
        #else
            return 0
        #endif
    }

    private static func entryPayloadBytes(in entries: [ChatEntry]) -> Int {
        var total = 0
        for entry in entries {
            switch entry.content {
            case .user(let message):
                total += message.text.utf8.count
            case .assistant(let message):
                total += message.text.utf8.count
            case .reasoning(let reasoning):
                total += reasoning.text.utf8.count
            case .tool(let tool):
                total += tool.title.utf8.count + (tool.subtitle?.utf8.count ?? 0) + (tool.note?.utf8.count ?? 0)
                    + (tool.preview?.text.utf8.count ?? 0)
            case .notice(let notice):
                total += notice.title.utf8.count + (notice.detail?.utf8.count ?? 0)
                    + (notice.rawDetail?.utf8.count ?? 0)
            case .questions, .plan, .divider:
                break
            }
        }
        return total
    }

    private static func prepareFixture(from source: String) async throws -> (
        files: VirtualHostFiles, held: [Data], totalBytes: Int
    ) {
        let data = try Data(contentsOf: URL(fileURLWithPath: source))
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) + Data([0x0A]) }
        if lines.last == Data([0x0A]) { lines.removeLast() }
        let held = Array(lines.suffix(Self.heldBack))
        var initial = Data()
        initial.reserveCapacity(data.count)
        for line in lines.dropLast(Self.heldBack) {
            initial.append(line)
        }
        let files = VirtualHostFiles()
        await files.write(initial, at: Self.path)
        return (files, held, data.count)
    }

    private static func ms(_ start: CFTimeInterval, _ end: CFTimeInterval = CACurrentMediaTime()) -> Double { (end - start) * 1000 }

    @Test func thisClaudeSessionAppendsEveryRealRecordToADrawnFrame() async throws {
        guard let source = ProcessInfo.processInfo.environment["HEELER_CLAUDE_TRANSCRIPT"] else { return }
        let (files, held, totalBytes) = try await Self.prepareFixture(from: source)
        let baseline = Self.footprintMB()
        let engine = ChatConversationEngine(
            reference: ConversationReference(program: .claude, sessionID: Self.session),
            cacheKey: ChatCacheKey(hostID: UUID(), herdrSession: "", program: .claude, conversationID: Self.session),
            files: files.hostFiles(), cache: VolatileChatTranscriptCache(),
            adapter: try #require(ChatTranscriptAdapter.standard(for: .claude)), now: { Date() })
        let context = ChatProjectionContext(activity: .working)
        await engine.setBrowseEviction(true)

        let controller = ChatTimelineController(actions: ChatTimelineActions())
        let model = ChatTimelineModel()
        controller.timelineModel = model
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }
        let frames = Frames()
        frames.start()
        defer { frames.stop() }
        _ = await frames.next()

        var revision = 0
        func show(_ snapshot: ChatConversationSnapshot) async -> Double {
            revision += 1
            let transcript = snapshot.transcript
            model.updateIfNeeded(
                conversation: 1,
                input: ChatTimelineInput(entries: transcript.entries, pending: [], older: snapshot.older, entriesRevision: revision),
                turns: transcript.turns, precedingTurnEnd: transcript.precedingTurnEnd,
                signals: ChatTurnSignals(
                    activity: .working, isBackgroundWorkRunning: false, foldsFinishedTurns: true, isLive: true,
                    olderAwaitsUser: false),
                isReady: true)
            await model.settled()
            let start = CACurrentMediaTime()
            controller.apply(model.state)
            window.layoutIfNeeded()
            return Self.ms(start)
        }

        frames.reset()
        let openStart = CACurrentMediaTime()
        var snapshot = await engine.open(directories: ["/home/dev/proj"], context: context)
        let openApply = await show(snapshot)
        let openFrame = Self.ms(openStart, await frames.next())
        func logMem(_ phase: String, _ snap: ChatConversationSnapshot) async {
            let raw = Self.rawFootprintMB() - baseline
            let relieved = Self.footprintMB() - baseline
            let resident = Self.residentMB()
            let payloadKB = Self.entryPayloadBytes(in: snap.transcript.entries) / 1_024
            let fileMB = Double((try? await files.fileStatus(atPath: Self.path))?.size ?? 0) / 1_048_576
            let layoutRows = (controller.timeline.collectionViewLayout as? ChatTimelineLayout)?.itemIDs().count ?? 0
            print(
                "DIAG claude.session.mem phase=\(phase) rawDeltaMB=\(String(format: "%.1f", raw)) "
                    + "relievedDeltaMB=\(String(format: "%.1f", relieved)) residentMB=\(String(format: "%.1f", resident)) "
                    + "entries=\(snap.transcript.entries.count) entryPayloadKB=\(payloadKB) "
                    + "projCache=\(controller.projectionCacheCount) layoutRows=\(layoutRows) "
                    + "modelHeights=\(model.measuredHeights.count) hostFileMB=\(String(format: "%.1f", fileMB))")
        }
        print(
            "PERF claude.session open fileMB=\(String(format: "%.1f", Double(totalBytes) / 1_048_576)) "
                + "phase=\(snapshot.phase) entries=\(snapshot.transcript.entries.count) toFrameMs=\(String(format: "%.1f", openFrame)) "
                + "applyMs=\(String(format: "%.1f", openApply)) longestGapMs=\(String(format: "%.1f", frames.longestGapMs)) "
                + "footprintMB=\(String(format: "%.1f", Self.footprintMB() - baseline))")
        await logMem("open", snapshot)

        var worst: [(ms: Double, gap: Double, bytes: Int, index: Int)] = []
        var total = 0.0
        for (index, line) in held.enumerated() {
            frames.reset()
            await files.append(line, to: Self.path)
            let start = CACurrentMediaTime()
            snapshot = await engine.poll(context: context)
            let apply = await show(snapshot)
            let toFrame = Self.ms(start, await frames.next())
            total += toFrame
            worst.append((toFrame, max(frames.longestGapMs, apply), line.count, index))
            if index % 50 == 49 {
                print(
                    "GROWTH claude.session appended=\(index + 1) entries=\(snapshot.transcript.entries.count) "
                        + "footprintMB=\(String(format: "%.1f", Self.footprintMB() - baseline))")
            }
        }
        worst.sort { $0.gap > $1.gap }
        for row in worst.prefix(8) {
            print(
                "PERF claude.session slowappend index=\(row.index) recordKB=\(row.bytes / 1024) toFrameMs=\(String(format: "%.1f", row.ms)) "
                    + "longestMainGapMs=\(String(format: "%.1f", row.gap))")
        }
        let gaps = worst.map(\.gap).sorted()
        let p95 = gaps.isEmpty ? 0 : gaps[min(gaps.count - 1, Int(Double(gaps.count) * 0.95))]
        print(
            "PERF claude.session follow appends=\(held.count) toFrameMeanMs=\(String(format: "%.1f", total / Double(max(held.count, 1)))) "
                + "gapP95Ms=\(String(format: "%.1f", p95)) gapWorstMs=\(String(format: "%.1f", gaps.last ?? 0)) "
                + "footprintMB=\(String(format: "%.1f", Self.footprintMB() - baseline))")
        await logMem("appends", snapshot)

        let timeline = controller.timeline
        func dragScroll(to y: CGFloat) {
            controller.scrollViewWillBeginDragging(timeline)
            timeline.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            controller.scrollViewDidEndDragging(timeline, willDecelerate: false)
        }
        frames.reset()
        var stepWorst = 0.0
        let travel = max(0, timeline.contentSize.height - timeline.bounds.height)
        for step in stride(from: 40, through: 0, by: -1) {
            let start = CACurrentMediaTime()
            dragScroll(to: travel * Double(step) / 40)
            window.layoutIfNeeded()
            stepWorst = max(stepWorst, Self.ms(start))
            _ = await frames.next()
        }
        print(
            "PERF claude.session scroll contentPt=\(Int(timeline.contentSize.height)) worstStepMs=\(String(format: "%.1f", stepWorst)) "
                + "longestGapMs=\(String(format: "%.1f", frames.longestGapMs)) footprintMB=\(String(format: "%.1f", Self.footprintMB() - baseline))")
        // Scroll back the way a reader does: ask for older history page after page, until 40 MB of the file is
        // loaded or it reaches the start, showing each page and timing it to the next frame.
        let newestAtOpen = snapshot.transcript.entries.last?.id
        var page = 0
        var rawPeak = 0.0
        func samplePeaks() { rawPeak = max(rawPeak, Self.rawFootprintMB() - baseline) }
        var worstPage = (ms: 0.0, gap: 0.0, entries: 0)
        while snapshot.older != .reachedStart, page < 120 {
            frames.reset()
            let start = CACurrentMediaTime()
            snapshot = await engine.loadOlder(context: context, automatic: false)
            var searches = 0
            while snapshot.older == .loading, searches < 400 {
                snapshot = await engine.loadOlder(context: context, automatic: false)
                searches += 1
            }
            #expect(snapshot.older != .loading, "page \(page) still searched after \(searches) requests")
            _ = await show(snapshot)
            dragScroll(to: 0)
            window.layoutIfNeeded()
            let toFrame = Self.ms(start, await frames.next())
            page += 1
            if frames.longestGapMs > worstPage.gap { worstPage = (toFrame, frames.longestGapMs, snapshot.transcript.entries.count) }
            samplePeaks()
            if page % 10 == 0 {
                print(
                    "GROWTH claude.session.older page=\(page) entries=\(snapshot.transcript.entries.count) "
                        + "readOffsetMB=\(String(format: "%.1f", Double(snapshot.readOffset) / 1_048_576)) "
                        + "contentPt=\(Int(timeline.contentSize.height)) rawMB=\(String(format: "%.1f", Self.rawFootprintMB() - baseline))")
            }
        }
        let olderRaw = Self.rawFootprintMB() - baseline
        print(
            "PERF claude.session.older pages=\(page) entries=\(snapshot.transcript.entries.count) older=\(snapshot.older) "
                + "worstPageToFrameMs=\(String(format: "%.1f", worstPage.ms)) worstPageGapMs=\(String(format: "%.1f", worstPage.gap)) "
                + "atEntries=\(worstPage.entries) rawMB=\(String(format: "%.1f", olderRaw))")
        await logMem("older", snapshot)
        frames.reset()
        var olderStepWorst = 0.0
        let olderTravel = max(0, timeline.contentSize.height - timeline.bounds.height)
        for step in 0...60 {
            let start = CACurrentMediaTime()
            dragScroll(to: olderTravel * Double(step) / 60)
            window.layoutIfNeeded()
            olderStepWorst = max(olderStepWorst, Self.ms(start))
            _ = await frames.next()
        }
        print(
            "PERF claude.session.olderScroll contentPt=\(Int(timeline.contentSize.height)) worstStepMs=\(String(format: "%.1f", olderStepWorst)) "
                + "longestGapMs=\(String(format: "%.1f", frames.longestGapMs)) rawMB=\(String(format: "%.1f", Self.rawFootprintMB() - baseline))")
        let reachedStart = snapshot.older == .reachedStart && snapshot.windowStart == 0
        let olderReport = "the reader stopped at \(snapshot.older) after \(page) pages"
        let heldLiveTail = await engine.holdsLiveTail
        samplePeaks()

        // Scroll back down the way a reader does: the gap below the history shown reads page after page toward the
        // live tail, which joins it.
        var forward = 0
        var worstForward = (ms: 0.0, gap: 0.0)
        var worstAnchorShift = 0.0
        var anchorsChecked = 0
        var anchorsLost = 0
        var pagesWithoutAnchor = 0
        let rowLayout = try #require(timeline.collectionViewLayout as? ChatTimelineLayout)
        let gapRow = ChatRowID.entry(ChatEntryID("history-gap"))
        func visibleRows() -> [ChatRowID] {
            let ids = rowLayout.itemIDs()
            return timeline.indexPathsForVisibleItems.compactMap { $0.item < ids.count ? ids[$0.item] : nil }
        }
        func top(of id: ChatRowID) -> Double? {
            guard visibleRows().contains(id), let index = rowLayout.itemIDs().firstIndex(of: id),
                let attributes = timeline.layoutAttributesForItem(at: IndexPath(item: index, section: 0))
            else { return nil }
            return attributes.frame.minY - timeline.contentOffset.y
        }
        /// Centres the gap and returns the row above it with where it sits. Rows measure after the jump and move the
        /// content, so it looks again after a frame, a few times, before it gives up.
        func centeredAnchor() async -> (id: ChatRowID, top: Double)? {
            for _ in 0..<5 {
                let ids = rowLayout.itemIDs()
                guard let gap = ids.firstIndex(of: gapRow), gap > 0,
                    let gapAttributes = timeline.layoutAttributesForItem(at: IndexPath(item: gap, section: 0))
                else { return nil }
                let wanted = max(0, min(gapAttributes.frame.midY - timeline.bounds.height / 2, timeline.contentSize.height - timeline.bounds.height))
                dragScroll(to: wanted)
                window.layoutIfNeeded()
                if let shown = top(of: ids[gap - 1]) { return (ids[gap - 1], shown) }
                _ = await frames.next()
            }
            return nil
        }
        while snapshot.newer == .available, forward < 400 {
            // The reader sits at the gap: the row above it is the anchor, and it must stay on screen where it was
            // across every page, the one that joins the live tail included.
            let anchor = await centeredAnchor()
            let ids = rowLayout.itemIDs()
            if anchor == nil {
                if pagesWithoutAnchor == 0 {
                    let inSnapshot = snapshot.transcript.entries.firstIndex { $0.id.rawValue == "history-gap" }
                    let inRows = ids.firstIndex(of: gapRow)
                    print(
                        "DIAG claude.session.gap snapshotEntries=\(snapshot.transcript.entries.count) gapInSnapshot=\(String(describing: inSnapshot)) "
                            + "rows=\(ids.count) gapInRows=\(String(describing: inRows)) visibleRows=\(visibleRows().count) "
                            + "newer=\(snapshot.newer) contentPt=\(Int(timeline.contentSize.height)) offsetY=\(Int(timeline.contentOffset.y)) "
                            + "isFollowing=\(controller.isFollowing) visibleItems=\(timeline.indexPathsForVisibleItems.map(\.item).sorted())")
                }
                pagesWithoutAnchor += 1
            }
            frames.reset()
            let start = CACurrentMediaTime()
            snapshot = await engine.loadNewer(context: context)
            _ = await show(snapshot)
            let toFrame = Self.ms(start, await frames.next())
            forward += 1
            if let anchor {
                let targetID = controller.resolvedAnchorRow(for: anchor.id) ?? anchor.id
                if let after = top(of: targetID) {
                    anchorsChecked += 1
                    worstAnchorShift = max(worstAnchorShift, abs(after - anchor.top))
                } else {
                    if anchorsLost < 5 {
                        let afterIDs = rowLayout.itemIDs()
                        let afterGap = afterIDs.firstIndex(of: gapRow)
                        let afterGapPrev = afterGap.flatMap { $0 > 0 ? afterIDs[$0 - 1] : nil }
                        print(
                            "DIAG claude.session.lostAnchor page=\(forward) anchorID=\(anchor.id) "
                                + "inRows=\(afterIDs.contains(anchor.id)) visible=\(visibleRows().count) "
                                + "afterGapPrev=\(String(describing: afterGapPrev)) offsetY=\(Int(timeline.contentOffset.y))")
                    }
                    anchorsLost += 1
                }
            }
            if frames.longestGapMs > worstForward.gap { worstForward = (toFrame, frames.longestGapMs) }
            samplePeaks()
        }
        samplePeaks()
        await logMem("end", snapshot)
        let grown = Self.rawFootprintMB() - baseline
        let relievedEnd = Self.footprintMB() - baseline
        print(
            "PERF claude.session.newer pages=\(forward) newer=\(snapshot.newer) entries=\(snapshot.transcript.entries.count) "
                + "worstPageToFrameMs=\(String(format: "%.1f", worstForward.ms)) worstPageGapMs=\(String(format: "%.1f", worstForward.gap)) "
                + "rawPeakMB=\(String(format: "%.1f", rawPeak)) endRawMB=\(String(format: "%.1f", grown)) endRelievedMB=\(String(format: "%.1f", relievedEnd)) heldLiveTail=\(heldLiveTail) "
                + "anchorsChecked=\(anchorsChecked) anchorsLost=\(anchorsLost) pagesWithoutAnchor=\(pagesWithoutAnchor) "
                + "worstAnchorShiftPt=\(String(format: "%.1f", worstAnchorShift))")
        #expect(reachedStart, "\(olderReport)")
        #expect(heldLiveTail, "paging back never let go of the newest end, so the live tail was never read on its own")
        let live1 = await engine.holdsLiveTail
        #expect(snapshot.newer == .none && !live1, "paging forward stopped at \(snapshot.newer) after \(forward) pages")
        #expect(snapshot.transcript.entries.last?.id == newestAtOpen, "the newest row after paging forward is \(String(describing: snapshot.transcript.entries.last?.id)), not the one the file ends with")
        #expect(
            anchorsLost == 0 && pagesWithoutAnchor == 0 && anchorsChecked == forward,
            "\(anchorsChecked) of \(forward) pages kept the row above the gap on screen; \(anchorsLost) lost it, \(pagesWithoutAnchor) had none to check")
        #expect(worstAnchorShift < 2, "the row above the gap moved \(worstAnchorShift) pt across a page toward the tail")
        #expect(
            rawPeak < 40,
            "browsing the file back and forth peaked \(rawPeak) MB above the baseline with no forced relief, and held \(relievedEnd) MB at the end after it; the bar is 40 MB")
        #expect(worstForward.gap < 250, "a page toward the tail blocked the main thread for \(worstForward.gap) ms")
        #expect((gaps.last ?? 0) < 250, "an append blocked the main thread for \(gaps.last ?? 0) ms")
        #expect(worstPage.gap < 250, "an older page blocked the main thread for \(worstPage.gap) ms")
    }
}
#endif
