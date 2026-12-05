import CoreGraphics
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// Production-sized /ambition 10x benchmark suite covering the exact hot paths
/// that drive long-chat CPU/hangs on device:
/// 1. AgySwarmSnapshot.holdsActivePace / isRoleWorkerName (0x8BADF00D watchdog killer)
/// 2. ChatTimelineProjection.project across 250 settled turns (>160 LRU thrash cliff)
/// 3. ChatTimelineLayout.prepare + ChatTimelineGeometry self-sizing at 4,000 rows
/// 4. ChatRowBuilder streaming edits at 4,000 entries
/// 5. ChatTimelineInput equality at 4,000 entries when entriesRevision increments
/// 6. BlockedCardStore.update(transcript:) at 4,000 entries
@MainActor
@Suite("Long chat ambition perf", .serialized)
struct LongChatAmbitionPerfTests {
    private static func elapsedMs(_ start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000
    }

    private static func makeLongEntries(turns: Int) -> ([ChatEntry], [ChatTurn]) {
        var entries: [ChatEntry] = []
        var chatTurns: [ChatTurn] = []
        entries.reserveCapacity(turns * 4)
        chatTurns.reserveCapacity(turns)
        var offset: UInt64 = 0
        for turn in 0..<turns {
            let userID = ChatEntryID("u-\(turn)")
            let toolID = ChatEntryID("t-\(turn)")
            let reasonID = ChatEntryID("r-\(turn)")
            let answerID = ChatEntryID("a-\(turn)")
            let startDate = Date(timeIntervalSince1970: 1_700_000_000 + Double(turn * 30))
            let endDate = startDate.addingTimeInterval(12)

            entries.append(ChatEntry(
                id: userID, sourceOffset: offset,
                content: .user(ChatUserMessage(text: "Turn \(turn): investigate performance and inspect line 1\nline 2\nline 3"))))
            offset += 100

            entries.append(ChatEntry(
                id: reasonID, sourceOffset: offset,
                content: .reasoning(ChatReasoning(text: "Checking turn \(turn) state before running command."))))
            offset += 100

            entries.append(ChatEntry(
                id: toolID, sourceOffset: offset,
                content: .tool(ChatToolActivity(
                    kind: .command, name: "Bash", title: "run step \(turn)",
                    status: .succeeded, callID: "call-\(turn)",
                    preview: ChatToolPreview(text: "ok line 1\nok line 2\nok line 3", isTruncated: false)))))
            offset += 100

            entries.append(ChatEntry(
                id: answerID, sourceOffset: offset,
                content: .assistant(ChatAssistantMessage(
                    text: SwarmPerfFixture.body(bytes: 2_400, seed: turn + 1, citing: nil)))))
            offset += 100

            chatTurns.append(ChatTurn(
                firstEntryID: userID, startedAt: startDate, endedAt: endDate, ending: .completed))
        }
        return (entries, chatTurns)
    }

    @Test func swarmActivePaceChecksOn20MemberSwarm() {
        let members: [AgySwarmSnapshot.Member] = (0..<20).map { i in
            let name = i == 0 ? "coordinator" : (i == 1 ? "narrator" : (i == 2 ? "monitor-1" : "worker-\(i)"))
            let role = i == 0 ? "coordinator" : "worker"
            return AgySwarmSnapshot.Member(
                name: name, conversationID: "conv-\(i)", role: role, model: "gemini-3-pro",
                workspaceMode: "inherit", wakeMode: "auto",
                status: i % 3 == 0 ? .working : .waiting,
                isKilled: false, isStuck: false, steps: 10, posts: 2, unread: 0,
                lastReadSeq: 1, lastPostSeq: 1, activity: "working", failure: nil, channels: [])
        }
        let snapshot = AgySwarmSnapshot(
            id: "swarm-1", title: "Perf", head: 10, members: members,
            messages: [], boardRevision: 1, channels: [], systemAlerts: [], overview: nil, isLive: true)

        var activeCount = 0
        let start = ContinuousClock.now
        for _ in 0..<250 {
            if snapshot.holdsActivePace { activeCount += 1 }
        }
        let ms = Self.elapsedMs(start)
        print("TIMING ambition.swarmActivePace250x20 ms=\(String(format: "%.3f", ms)) active=\(activeCount)")
        #expect(activeCount == 250)
        #expect(ms < 10.0, "holdsActivePace regressed: \(ms) ms (was 126.5 ms before regex removal)")
    }

    @Test func projectionAcross250SettledTurnsAndStreamingTail() async {
        let (entries, turns) = Self.makeLongEntries(turns: 250)
        let builder = ChatRowBuilder()
        var rows = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 1))
        let cache = ChatTimelineProjection.Cache()
        let signals = ChatTurnSignals(activity: .working)

        // Warm one pass.
        _ = ChatTimelineProjection.project(rows, turns: turns, signals: signals, open: [], cache: cache)

        let lastIndex = rows.count - 1
        var totalMs = 0.0
        for tick in 0..<10 {
            let old = rows[lastIndex]
            let newText = SwarmPerfFixture.body(bytes: 2_400 + tick * 120, seed: 999 + tick, citing: nil)
            rows[lastIndex] = ChatRow(
                id: old.id,
                content: .assistant(source: newText, blocks: ChatMarkdown.blocks(from: newText)),
                revision: old.revision + 1,
                topSpacing: old.topSpacing)

            let start = ContinuousClock.now
            let projected = ChatTimelineProjection.project(rows, turns: turns, signals: signals, open: [], cache: cache)
            totalMs += Self.elapsedMs(start)
            #expect(!projected.rows.isEmpty)
        }
        let meanMs = totalMs / 10.0
        print("TIMING ambition.projection250Turns meanMs=\(String(format: "%.3f", meanMs)) totalMs=\(String(format: "%.3f", totalMs))")
        #expect(meanMs < 3.0, "250-turn projection regressed: \(meanMs) ms (was 6.98 ms before prefix cache)")
    }

    @Test func layoutPrepareAndGeometrySelfSizingAt4000Rows() async {
        let (entries, _) = Self.makeLongEntries(turns: 1_000) // 4,000 rows
        let builder = ChatRowBuilder()
        let rows = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 1))
        let rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })

        let layout = ChatTimelineLayout()
        var currentIDs = rows.map(\.id)
        layout.itemIDs = { currentIDs }
        layout.rowRevision = { id in
            guard let row = rowsByID[id] else { return nil }
            var key = Hasher()
            key.combine(row.revision)
            key.combine(row.topSpacing)
            return key.finalize()
        }
        layout.rowInfo = { id in
            guard let row = rowsByID[id] else { return nil }
            var key = Hasher()
            key.combine(row.revision)
            key.combine(row.topSpacing)
            return (row.seed, row.extent(in: .comfortable, percent: 100), key.finalize())
        }

        let collectionView = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 800), collectionViewLayout: layout)
        layout.prepare()

        // Seed measured heights for all 4,000 rows (simulating a long scrolled chat).
        let traits = collectionView.traitCollection
        let category = "\(traits[ChatReadingTrait.self])|\(traits.preferredContentSizeCategory.rawValue)|\(traits.chatFont.rawValue)|\(traits[ChatPercentTrait.self])|\(traits[ChatDensityTrait.self].rawValue)"
        var seeded: [ChatRowID: ChatMeasuredHeight] = [:]
        seeded.reserveCapacity(rows.count)
        for row in rows {
            var key = Hasher()
            key.combine(row.revision)
            key.combine(row.topSpacing)
            seeded[row.id] = ChatMeasuredHeight(height: 64, width: 390, contentSizeCategory: category, revision: key.finalize())
        }
        let seedStart = ContinuousClock.now
        layout.seedMeasurements(seeded)
        let seedMs = Self.elapsedMs(seedStart)

        // Append 1 new tail row across 10 ticks and measure prepare().
        var prepareTotalMs = 0.0
        for tick in 0..<10 {
            let newID = ChatRowID.entry(ChatEntryID("tail-\(tick)"))
            currentIDs.append(newID)
            let start = ContinuousClock.now
            layout.prepare()
            prepareTotalMs += Self.elapsedMs(start)
        }
        let prepareMeanMs = prepareTotalMs / 10.0

        // Measure 100 self-size updates near the top/middle of a 4,000-row geometry.
        var geometry = ChatTimelineGeometry(heights: Array(repeating: 64, count: 4_000), visibleHeight: 800)
        let geoStart = ContinuousClock.now
        for i in 0..<100 {
            geometry.setHeight(CGFloat(72 + (i % 40)), at: i * 10)
            _ = geometry.minY(at: 3_500)
            _ = geometry.indices(from: CGFloat(i * 600), to: CGFloat(i * 600 + 800))
        }
        let geoMs = Self.elapsedMs(geoStart)

        print("TIMING ambition.layout4k seedMs=\(String(format: "%.3f", seedMs)) prepareMeanMs=\(String(format: "%.3f", prepareMeanMs)) geo100Ms=\(String(format: "%.3f", geoMs))")
        #expect(geometry.count == 4_000)
        #expect(seedMs < 25.0, "seedMeasurements regressed: \(seedMs) ms (was 608.8 ms)")
        #expect(prepareMeanMs < 5.0, "prepare() tail append regressed: \(prepareMeanMs) ms (was 28.3 ms)")
        #expect(geoMs < 2.0, "Fenwick geometry self-size regressed: \(geoMs) ms (was 17.1 ms)")
    }

    @Test func builderStreamEditAndInputCompareAndBlockedUpdateAt4000Entries() async {
        var (entries, _) = Self.makeLongEntries(turns: 1_000) // 4,000 entries
        let builder = ChatRowBuilder()
        _ = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 1))

        let last = entries.count - 1
        var editTotalMs = 0.0
        var compareTotalMs = 0.0
        var prevInput = ChatTimelineInput(entries: entries, entriesRevision: 1)

        for edit in 0..<20 {
            let nextText = SwarmPerfFixture.body(bytes: 2_400 + (edit + 1) * 180, seed: 50_000 + edit, citing: nil)
            entries[last] = ChatEntry(
                id: entries[last].id, sourceOffset: entries[last].sourceOffset,
                content: .assistant(ChatAssistantMessage(text: nextText)))
            let nextInput = ChatTimelineInput(entries: entries, entriesRevision: 2 + edit)

            let cmpStart = ContinuousClock.now
            let equal = (prevInput == nextInput)
            compareTotalMs += Self.elapsedMs(cmpStart)
            #expect(!equal)
            prevInput = nextInput

            let buildStart = ContinuousClock.now
            let built = await builder.rows(for: nextInput)
            editTotalMs += Self.elapsedMs(buildStart)
            #expect(built.count == 4_000)
        }

        let blocked = BlockedCardStore(program: .agy, io: .unavailable)
        let transcript = ChatTranscript(entries: entries)
        let blockedStart = ContinuousClock.now
        for tick in 0..<20 {
            blocked.update(transcript: transcript, recordEnd: UInt64(400_000 + tick * 100))
        }
        let blockedMs = Self.elapsedMs(blockedStart)

        let compareMeanMs = compareTotalMs / 20.0
        print(
            "TIMING ambition.stream4k builderMeanMs=\(String(format: "%.3f", editTotalMs / 20.0)) "
                + "compareMeanMs=\(String(format: "%.3f", compareMeanMs)) "
                + "blocked20Ms=\(String(format: "%.3f", blockedMs))")
        #expect(compareMeanMs < 0.25, "ChatTimelineInput.== regressed: \(compareMeanMs) ms (was 1.60 ms)")
        #expect(blockedMs < 8.0, "BlockedCardStore.update regressed: \(blockedMs) ms (was 19.3 ms)")
    }

    @Test func builderIncrementalStreamAppendAt4000Entries() async {
        var (entries, _) = Self.makeLongEntries(turns: 1_000) // 4,000 entries
        let builder = ChatRowBuilder()
        _ = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 1))

        let last = entries.count - 1
        var text = SwarmPerfFixture.body(bytes: 3_000, seed: 77_001, citing: nil)
        entries[last] = ChatEntry(
            id: entries[last].id, sourceOffset: entries[last].sourceOffset,
            content: .assistant(ChatAssistantMessage(text: text)))
        _ = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 2))

        var editTotalMs = 0.0
        for edit in 0..<20 {
            text += "\n\nAnother streamed paragraph \(edit) describing the optimization step."
            entries[last] = ChatEntry(
                id: entries[last].id, sourceOffset: entries[last].sourceOffset,
                content: .assistant(ChatAssistantMessage(text: text)))
            let start = ContinuousClock.now
            let built = await builder.rows(for: ChatTimelineInput(entries: entries, entriesRevision: 3 + edit))
            editTotalMs += Self.elapsedMs(start)
            #expect(built.count == 4_000)
        }
        let meanMs = editTotalMs / 20.0
        print("TIMING ambition.incrementalStream4k meanMs=\(String(format: "%.3f", meanMs))")
        #expect(meanMs < 2.0, "Incremental streaming builder regressed: \(meanMs) ms (was 4.76 ms)")
    }

    @Test func timelineDiffPlanCorrectnessAndOrderPreservation() {
        func ids(_ nums: [Int]) -> [ChatRowID] {
            nums.map { .entry(ChatEntryID("r\($0)")) }
        }
        func apply(_ plan: ChatTimelineDiff.Plan, from old: [ChatRowID], to new: [ChatRowID]) -> [ChatRowID] {
            switch plan {
            case .noChange:
                return old
            case .reload:
                return new
            case .batch(let deletes, let inserts):
                var working = old
                for index in deletes.sorted(by: >) {
                    working.remove(at: index)
                }
                for index in inserts.sorted() {
                    working.insert(new[index], at: index)
                }
                return working
            }
        }

        // Exact cases
        #expect(ChatTimelineDiff.plan(from: ids([1, 2, 3]), to: ids([1, 2, 3])) == .noChange)
        #expect(
            ChatTimelineDiff.plan(from: ids([1, 2, 3]), to: ids([1, 2, 3, 4, 5]))
                == .batch(deletes: [], inserts: [3, 4]))
        #expect(
            ChatTimelineDiff.plan(from: ids([0, 3, 4]), to: ids([0, 1, 2, 3, 4]))
                == .batch(deletes: [], inserts: [1, 2]))
        #expect(
            ChatTimelineDiff.plan(from: ids([0, 1, 2, 3, 4]), to: ids([0, 3, 4]))
                == .batch(deletes: [1, 2], inserts: []))
        // Multi-region non-reordering edit preserves surviving middle item 3
        #expect(
            ChatTimelineDiff.plan(from: ids([0, 1, 2, 3, 4, 5]), to: ids([0, 10, 3, 20, 5]))
                == .batch(deletes: [1, 2, 4], inserts: [1, 3]))
        // Out-of-order move falls back to .reload
        #expect(ChatTimelineDiff.plan(from: ids([1, 2, 3]), to: ids([1, 3, 2])) == .reload)
        // Overflow falls back to .reload
        #expect(ChatTimelineDiff.plan(from: ids([1]), to: ids(Array(1...20)), maxBatchChanges: 5) == .reload)

        // Deterministic property test: 100 monotonic subsequence/insertion mutations
        var state: UInt64 = 0x5EED_BEEF_1234
        func nextRand(_ upper: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(max(1, upper)))
        }
        var nextFresh = 1_000
        for _ in 0..<100 {
            let baseCount = 5 + nextRand(25)
            let old = ids(Array(0..<baseCount))
            var newNums: [Int] = []
            for i in 0..<baseCount {
                if nextRand(4) != 0 { newNums.append(i) }
                if nextRand(5) == 0 {
                    newNums.append(nextFresh)
                    nextFresh += 1
                }
            }
            let new = ids(newNums)
            let plan = ChatTimelineDiff.plan(from: old, to: new)
            #expect(plan != .reload)
            #expect(apply(plan, from: old, to: new) == new)
        }
    }

    @Test func nativeMarkdownMatchesSwiftUIHeightAndRespondsToDynamicTypeAndCopy() throws {
        let richMarkdown = """
            # Architecture Overview

            This paragraph verifies **strong**, *italic*, `inline_code`, and ~~strikethrough~~ rendering across multiple wrapped lines on a phone column.

            ## Checklist Notes

            - First bullet item describing layout fidelity and wrapping behavior
            - Second bullet item with `code_token` inside a list
              - Nested bullet item with additional wrapped content
            1. Numbered step one
            2. Numbered step two

            > Quoted note explaining why single-view native rendering avoids SwiftUI graph churn.

            ---

            ```swift
            struct FastPath {
                let count: Int = 42
                func label() -> String { "ok" }
            }
            ```

            | Track | Tok/s | Note |
            | :--- | :---: | ---: |
            | TP1 | 184 | baseline |
            | TP4 | 512 | steady state |

            | Col1 | Col2 | Col3 | Col4 | Col5 |
            | --- | --- | --- | --- | --- |
            | a1 | b1 | c1 | d1 | e1 |
            | a2 | b2 | c2 | d2 | e2 |
            """

        let blocks = ChatMarkdown.blocks(from: richMarkdown)
        #expect(blocks.count >= 10)

        func measureHeight(
            blocks: [ChatMarkdownBlock],
            width: CGFloat,
            readsAsOne: Bool,
            size: DynamicTypeSize = .large,
            reading: ChatReadingStyle = .proportional
        ) -> CGFloat {
            let root = ChatMarkdownView(blocks: blocks)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.chatMarkdownReadsAsOne, readsAsOne)
                .environment(\.dynamicTypeSize, size)
                .environment(\.chatReadingStyle, reading)
            let host = UIHostingController(rootView: root)
            return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        }

        let nativeLarge = measureHeight(blocks: blocks, width: 358, readsAsOne: true, size: .large)
        let swiftUILarge = measureHeight(blocks: blocks, width: 358, readsAsOne: false, size: .large)
        #expect(nativeLarge > 300)
        #expect(swiftUILarge > 300)
        let relativeDelta = abs(nativeLarge - swiftUILarge) / max(1, swiftUILarge)
        #expect(relativeDelta < 0.12, "native height \(nativeLarge) diverged from SwiftUI height \(swiftUILarge)")

        // Narrower width wraps taller; larger Dynamic Type grows substantially.
        let nativeNarrow = measureHeight(blocks: blocks, width: 260, readsAsOne: true, size: .large)
        #expect(nativeNarrow > nativeLarge)
        let nativeAX2 = measureHeight(blocks: blocks, width: 358, readsAsOne: true, size: .accessibility2)
        #expect(nativeAX2 > nativeLarge * 1.25)

        // All reading styles lay out cleanly.
        for reading in [ChatReadingStyle.inherited, .proportional, .terminal(.menlo, points: 11)] {
            let h = measureHeight(blocks: blocks, width: 358, readsAsOne: true, reading: reading)
            #expect(h > 250)
        }

        // Mixed document with a web link uses segmented coalescing cleanly.
        let linkedBlocks = ChatMarkdown.blocks(from: "Intro paragraph.\n\nSee [docs](https://example.com) here.\n\nClosing paragraph.")
        let linkedHeight = measureHeight(blocks: linkedBlocks, width: 358, readsAsOne: true)
        #expect(linkedHeight > 40)

        // Verify the mounted native view exposes the code-block copy control and copies raw code.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let host = UIHostingController(
            rootView: ChatMarkdownView(blocks: blocks)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.chatMarkdownReadsAsOne, true)
                .environment(\.chatReadingStyle, .proportional)
                .frame(width: 358, alignment: .topLeading))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1_200)
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()

        func findCopyControl(in view: UIView) -> UIControl? {
            if let control = view as? UIControl, control.accessibilityIdentifier == "chat.code-block.copy" {
                return control
            }
            for subview in view.subviews {
                if let found = findCopyControl(in: subview) { return found }
            }
            return nil
        }

        let copyControl = try #require(findCopyControl(in: host.view))
        UIPasteboard.general.string = ""
        copyControl.sendActions(for: .touchUpInside)
        #expect(UIPasteboard.general.string?.contains("struct FastPath") == true)
    }

    @Test func nativeMarkdownCellReuseScrollBenchmarkBeatsSwiftUIBaseline() throws {
        let payloads: [[ChatMarkdownBlock]] = (1...20).map { seed in
            ChatMarkdown.blocks(from: SwarmPerfFixture.body(bytes: 3_000, seed: seed, citing: nil))
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let container = UIViewController()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = container
        window.isHidden = false
        window.layoutIfNeeded()

        func measureReuseBatch(readsAsOne: Bool) -> (totalMs: Double, heights: [CGFloat]) {
            ChatMarkdownRenderCache.shared.removeAll()
            let cell = UICollectionViewCell(frame: CGRect(x: 0, y: 0, width: 390, height: 200))
            container.view.addSubview(cell)
            defer { cell.removeFromSuperview() }

            var heights: [CGFloat] = []
            heights.reserveCapacity(payloads.count)
            let start = ContinuousClock.now
            for blocks in payloads {
                cell.contentConfiguration = UIHostingConfiguration {
                    ChatMarkdownView(blocks: blocks)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, ChatTimelineMetrics.horizontalPadding)
                        .environment(\.chatMarkdownReadsAsOne, readsAsOne)
                        .environment(\.chatReadingStyle, .proportional)
                }
                .margins(.all, 0)
                .minSize(width: 0, height: 0)
                let size = cell.contentView.systemLayoutSizeFitting(
                    CGSize(width: 390, height: UIView.layoutFittingCompressedSize.height),
                    withHorizontalFittingPriority: .required,
                    verticalFittingPriority: .fittingSizeLevel)
                cell.frame = CGRect(x: 0, y: 0, width: 390, height: size.height)
                cell.layoutIfNeeded()
                heights.append(size.height)
            }
            return (Self.elapsedMs(start), heights)
        }

        let swiftUI = measureReuseBatch(readsAsOne: false)
        let native = measureReuseBatch(readsAsOne: true)
        let nativeMean = native.totalMs / Double(payloads.count)
        let speedup = swiftUI.totalMs / max(0.001, native.totalMs)
        print(
            "TIMING ambition.markdown20x3KB nativeTotalMs=\(String(format: "%.2f", native.totalMs)) "
                + "nativeMeanMs=\(String(format: "%.2f", nativeMean)) "
                + "swiftUITotalMs=\(String(format: "%.2f", swiftUI.totalMs)) "
                + "speedup=\(String(format: "%.2f", speedup))x")
        #expect(native.heights.count == payloads.count)
        #expect(native.heights.allSatisfy { $0 > 200 })
        #expect(nativeMean < 6.0, "native 3 KB markdown cell layout took \(nativeMean) ms/cell")
        #expect(native.totalMs < swiftUI.totalMs, "native (\(native.totalMs) ms) should beat SwiftUI (\(swiftUI.totalMs) ms)")
    }
}
