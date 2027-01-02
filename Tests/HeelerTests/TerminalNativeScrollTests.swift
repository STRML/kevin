import CoreGraphics
import Foundation
import GhosttyTerminal
import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite(.serialized)
struct TerminalNativeScrollTests {
    private static func makeGrid(
        screen: CmuxGrid.Screen = .primary,
        columns: Int = 60,
        rows: [String],
        scrollback: [String] = [],
        historyRows: UInt64? = nil,
        rowSpaceRevision: UInt64? = 1,
        tracksMouse: Bool = false
    ) -> CmuxGrid {
        let rowSpans = rows.enumerated().compactMap { idx, text -> CmuxGrid.Span? in
            text.isEmpty ? nil : CmuxGrid.Span(row: idx, column: 0, text: text)
        }
        let sbSpans = scrollback.enumerated().compactMap { idx, text -> CmuxGrid.Span? in
            text.isEmpty ? nil : CmuxGrid.Span(row: idx, column: 0, text: text)
        }
        let modes: [CmuxGrid.Mode] = tracksMouse
            ? [CmuxGrid.Mode(code: 1000, on: true), CmuxGrid.Mode(code: 1006, on: true)]
            : []
        return CmuxGrid(
            surfaceID: "surf-1",
            renderEpoch: "epoch-1",
            columns: columns,
            rows: rows.count,
            isFull: true,
            activeScreen: screen,
            modes: modes,
            rowSpans: rowSpans,
            scrollbackSpans: sbSpans,
            scrollbackRows: scrollback.count,
            historyRows: historyRows ?? UInt64(scrollback.count),
            rowSpaceRevision: rowSpaceRevision,
            anchor: "screen")
    }

    @Test func primaryScreenLoadsDeepScrollbackAndMergesIncrementsWithoutReset() {
        var store = TerminalRowStore(maxRows: 300)
        let initialSB = (0..<200).map { "hist-\($0)" }
        let initialLive = (0..<20).map { "live-\($0)" }
        let first = store.ingest(Self.makeGrid(rows: initialLive, scrollback: initialSB, historyRows: 200))
        #expect(first.reset)
        #expect(store.bodyRows.count == 220)
        #expect(store.bodyRows.first?.plainText == "hist-0")
        #expect(store.bodyRows.last?.plainText == "live-19")

        // Next poll pushes 5 new lines into scrollback (only trailing 40 returned in poll).
        let tailSB = (165..<205).map { "hist-\($0)" }
        let nextLive = (5..<25).map { "live-\($0)" }
        let inc = store.ingest(Self.makeGrid(rows: nextLive, scrollback: tailSB, historyRows: 205))
        #expect(!inc.reset)
        #expect(inc.appendedBottomRows == 5)
        #expect(inc.trimmedTopRows == 0)
        #expect(store.bodyRows.count == 225)
        // Earlier history from the initial load is preserved intact.
        #expect(store.bodyRows.first?.plainText == "hist-0")
        #expect(store.bodyRows[204].plainText == "hist-204")
        #expect(store.bodyRows.last?.plainText == "live-24")

        // Exceeding maxRows trims from the top and reports exact trimmedTopRows.
        let bigSB = (205..<305).map { "hist-\($0)" }
        let trimUpdate = store.ingest(Self.makeGrid(rows: nextLive, scrollback: bigSB, historyRows: 305))
        #expect(!trimUpdate.reset)
        #expect(store.bodyRows.count == 300)
        #expect(trimUpdate.trimmedTopRows == 25)
        #expect(store.bodyRows.first?.plainText == "hist-25")
    }

    @Test func alternateScreenStitchesUpwardPrependStreamingAndPinnedBands() {
        var store = TerminalRowStore(maxRows: 500)
        let footer = ["────────────────────────────", "> input prompt", "Kevin (main) | auto | 8%"]

        // Initial frame at live bottom: 8 body rows + 3 pinned footer rows.
        let body0 = (10..<18).map { "message line \($0)" }
        _ = store.ingest(Self.makeGrid(screen: .alternate, rows: body0 + footer, tracksMouse: true))
        #expect(store.bodyRows.count == 11)

        // Scroll UP 3 rows into unseen older history: lines 7, 8, 9 enter at top; footer stays pinned.
        let body1 = (7..<15).map { "message line \($0)" }
        let up = store.ingest(Self.makeGrid(screen: .alternate, rows: body1 + footer, tracksMouse: true))
        #expect(!up.reset)
        #expect(up.prependedTopRows == 3)
        #expect(up.pinnedBandsChanged)
        #expect(store.pinnedBottomRows.count == 3)
        #expect(store.pinnedTopRows.isEmpty)
        #expect(store.liveWindowStart == 0)
        #expect(store.bodyRows.count == 11)
        #expect(store.bodyRows.first?.plainText == "message line 7")
        #expect(store.bodyRows.last?.plainText == "message line 17")
        #expect(store.distanceFromLiveBottom == 3)

        // Scroll back DOWN 3 rows: no new rows prepended, distanceFromLiveBottom returns to 0.
        let down = store.ingest(Self.makeGrid(screen: .alternate, rows: body0 + footer, tracksMouse: true))
        #expect(down.prependedTopRows == 0)
        #expect(store.distanceFromLiveBottom == 0)
        #expect(store.liveWindowStart == 3)

        // Streaming output pushes 2 new lines onto the bottom: older rows remain stitched above!
        let body2 = (12..<20).map { "message line \($0)" }
        let stream = store.ingest(Self.makeGrid(screen: .alternate, rows: body2 + footer, tracksMouse: true))
        #expect(stream.appendedBottomRows == 2)
        #expect(store.bodyRows.count == 13)
        #expect(store.bodyRows.first?.plainText == "message line 7")
        #expect(store.bodyRows.last?.plainText == "message line 19")
    }

    @Test func alternateScreenMatchesSmallKeyboardShrunkViewport() {
        // 5 scrolling body rows + 3 pinned footer rows (e.g. agy with software keyboard up).
        let footer = ["────────────", "> prompt", "status bar"]
        let oldBody = [
            "1. Normal screens never ran smooth scroll.",
            "2. Touch 1 on alt-screen is dead.",
            "3. Build 56 clamp froze upward drag.",
            "4. The cmux wheel pipe has a deadzone.",
            "5. Wrong physical primitive overall.",
        ]
        let newBody = [
            "0. Earlier context above the list.",
            "0b. Another earlier line of text.",
            "0c. Third earlier line of text.",
            "1. Normal screens never ran smooth scroll.",
            "2. Touch 1 on alt-screen is dead.",
        ]
        var store = TerminalRowStore()
        _ = store.ingest(Self.makeGrid(screen: .alternate, rows: oldBody + footer, tracksMouse: true))
        let update = store.ingest(Self.makeGrid(screen: .alternate, rows: newBody + footer, tracksMouse: true))
        #expect(!update.reset)
        #expect(update.prependedTopRows == 3)
        #expect(store.pinnedBottomRows.count == 3)
        #expect(store.bodyRows.count == 8)
    }

    @Test func historyScrollViewAlignsBottomEdgeLocksOffsetOnPrependAndBoundsTiles() {
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        // 37 rows * 16 pt = 592 pt, leaving 4 pt top origin and 4 pt bottom slack.
        host.updateMetrics(
            gridOrigin: CGPoint(x: 4, y: 4),
            cellSize: CGSize(width: 7.5, height: 16),
            columns: 50,
            rows: 37,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        let sb = (0..<400).map { "scrollback line \($0)" }
        let live = (0..<37).map { "live line \($0)" }
        host.ingest(Self.makeGrid(rows: live, scrollback: sb, historyRows: 400))

        // At live bottom: overlay stays hidden with zero retained tile bitmaps.
        #expect(host.isHidden)
        #expect(host.activeTileCountForTesting == 0)
        // Exact 0.0 pt bottom alignment: scrollView height == 37 * 16 = 592, maxOffsetY == 400 * 16 = 6400.
        #expect(abs(host.scrollView.bounds.height - 592) < 0.01)
        #expect(abs(host.maxOffsetY - 6400) < 0.01)

        // Scrolling into history reveals overlay and bounds rendered tiles to visible window + 1 margin.
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: 3200)
        host.scrollViewDidScroll(host.scrollView)
        #expect(!host.isHidden)
        #expect(host.activeTileCountForTesting > 0)
        #expect(host.activeTileCountForTesting <= 6)

        // Returning to live bottom hides overlay and purges all tile bitmaps.
        host.scrollToLiveBottom(animated: false)
        #expect(host.isHidden)
        #expect(host.activeTileCountForTesting == 0)
    }

    @Test func historyScrollViewLocksContentOffsetOnAlternateUpwardPrependAndTriggersPrefetch() {
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 320))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: 20,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        var requestedDirections: [Bool] = []
        host.onRequestRemoteScroll = { older, _ in requestedDirections.append(older) }

        let footer = ["────────────", "> prompt"]
        let body0 = (10..<28).map { "alt row \($0)" }
        host.ingest(Self.makeGrid(screen: .alternate, rows: body0 + footer, tracksMouse: true))

        // Simulate user pulling down into rubber-band at top edge (contentOffset.y = -20).
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: -20)
        host.scrollViewDidScroll(host.scrollView)
        #expect(requestedDirections == [true])

        // Mac responds with 3 older rows: contentOffset.y shifts by +3 * 16 = +48 -> +28 pt!
        let body1 = (7..<25).map { "alt row \($0)" }
        host.ingest(Self.makeGrid(screen: .alternate, rows: body1 + footer, tracksMouse: true))
        #expect(abs(host.scrollView.contentOffset.y - 28) < 0.01)
        #expect(host.store.pinnedBottomRows.count == 2)
    }

    @Test func headerBackdropInPortraitChatOverlayStaysAtTopNotMidScreen() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 669, height: 951)

        var backdropFrame: CGRect?
        let view = Color.black
            .ignoresSafeArea()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                ZStack(alignment: .top) {
                    AgentDetailHeaderBackdrop(color: .gray, top: 20)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { backdropFrame = $0 }
                    VStack {
                        Text("Kevin")
                        Spacer()
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        let controller = UIHostingController(rootView: view)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while backdropFrame == nil, ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
        }

        let frame = try #require(backdropFrame)
        let maxTop = window.safeAreaInsets.top + 8
        #expect(frame.minY <= maxTop, "Header backdrop must stay pinned at top, not centered mid-screen: \(frame)")
    }

    @Test @MainActor func nativeHistoryScrollTilesUseRetinaScaleAndTopLeftContentMode() {
        let overlay = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 240))
        overlay.updateMetrics(
            gridOrigin: CGPoint(x: 2.66, y: 2.66),
            cellSize: CGSize(width: 6.4, height: 14.33),
            columns: 60,
            rows: 16,
            fontSize: 8,
            fontFamily: nil,
            theme: .default)
        let grid = Self.makeGrid(
            screen: .primary,
            rows: (0..<16).map { "live-\($0)" },
            scrollback: (0..<40).map { "history-\($0)" })
        overlay.ingest(grid)
        overlay.layoutIfNeeded()
        overlay.scrollView.contentOffset = CGPoint(x: 0, y: 0)
        overlay.scrollViewDidScroll(overlay.scrollView)

        let tileViews = overlay.scrollView.subviews
            .flatMap(\.subviews)
            .compactMap { $0 as? UIImageView }
            .filter { !$0.isHidden && $0.image != nil }
        #expect(!tileViews.isEmpty)
        for iv in tileViews {
            #expect(iv.contentMode == .topLeft)
            #expect((iv.image?.scale ?? 0) >= 2.0)
        }
    }

    @Test func swarmMemberAndMessageDecodeRichMetadataFields() throws {
        let memberJSON = Data(#"""
        {
          "agent": "worker-1",
          "present": true,
          "state": "working",
          "doing": "Implementing Build 60",
          "role": "implementer",
          "track": "core",
          "model": "gemini-4-neon-high",
          "harness": "agy",
          "verified": true,
          "workspace": "/tmp/demo/repo",
          "joined": "2026-12-03T22:14:41+00:00",
          "state_at": "2026-12-04T02:55:47+00:00",
          "groups": ["ios", "perf"]
        }
        """#.utf8)
        let member = try JSONDecoder().decode(SwarmRoomMember.self, from: memberJSON)
        #expect(member.workspace == "/tmp/demo/repo")
        #expect(member.joinedDate != nil)
        #expect(member.stateUpdatedDate != nil)
        #expect(member.groups == ["ios", "perf"])

        let msgJSON = Data(#"""
        {
          "id": "1796336082192-0",
          "from": "worker-1",
          "to": "all",
          "topic": "build-60",
          "kind": "done",
          "reply_to": "1796336000000-0",
          "body": "Shipped cleanly."
        }
        """#.utf8)
        let msg = try JSONDecoder().decode(SwarmRoomMessage.self, from: msgJSON)
        #expect(msg.topic == "build-60")
        #expect(msg.kind == "done")
        #expect(msg.replyTo == "1796336000000-0")
        #expect(msg.sentAt != nil)

        let statsJSON = Data(#"""
        {
          "seats": {
            "worker-1": {"posts": 4, "bytes": 1975, "acks": 2, "deliveries": 3, "wakes": 1, "held": 0}
          }
        }
        """#.utf8)
        let stats = try JSONDecoder().decode(SwarmRoomStats.self, from: statsJSON)
        #expect(stats.seats["worker-1"]?.posts == 4)
        #expect(stats.seats["worker-1"]?.wakes == 1)
    }

    /// Interactive-style numbered + diagonal pattern transcript test simulating an alt-screen TUI
    /// (like agy / Claude Code) with sticky header, ticking status-bar footer, dynamic right-aligned
    /// `↓ NN lines` scroll badges (and optional blank edge row), erratic chunk sizes, transient
    /// unmatched frames, and bidirectional scrolling. Every single stitched row must match the
    /// underlying numbered diagonal transcript with zero missing rows, zero blacked-out bands,
    /// and zero leaked scroll badges.
    @Test func alternateScreenDiagonalNumberedScrollHasZeroMissingOrCorruptedRows() {
        let diagWidth = 24
        let totalRows = 300
        let transcript: [String] = (0..<totalRows).map { idx in
            let col = idx % diagWidth
            let diag = String(repeating: ".", count: col) + "*" + String(repeating: ".", count: diagWidth - 1 - col)
            return String(format: "ROW %03d | %@ | tail-%03d", idx, diag, idx)
        }

        let bodyHeight = 36
        let header = ["> Diagonal scroll integrity test", String(repeating: "─", count: 56)]
        func footer(tick: Int) -> [String] {
            [
                String(repeating: "─", count: 56),
                "> ",
                String(repeating: "─", count: 56),
                "Kevin (main) | auto | \(8 + (tick % 12))% | 3h\(String(format: "%02d", 59 - (tick % 60)))m",
            ]
        }

        func frame(scrollOffset: Int, tick: Int, blankAboveBadge: Bool = false) -> CmuxGrid {
            let bottomIndex = totalRows - scrollOffset
            let startIndex = max(0, bottomIndex - bodyHeight)
            var body = Array(transcript[startIndex..<bottomIndex])
            if scrollOffset > 0 {
                if blankAboveBadge, body.count >= 2 {
                    body[body.count - 2] = ""
                }
                let badge = String(repeating: " ", count: 36) + "↓ \(scrollOffset) lines"
                body[body.count - 1] = badge
            }
            return Self.makeGrid(
                screen: .alternate,
                columns: 60,
                rows: header + body + footer(tick: tick),
                tracksMouse: true)
        }

        for blankAboveBadge in [false, true] {
            let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 420, height: 672))
            host.updateMetrics(
                gridOrigin: .zero,
                cellSize: CGSize(width: 7, height: 16),
                columns: 60,
                rows: header.count + bodyHeight + 4,
                fontSize: 10,
                fontFamily: nil,
                theme: .default)

            // Seed at live bottom (scrollOffset == 0).
            host.ingest(frame(scrollOffset: 0, tick: 0, blankAboveBadge: blankAboveBadge))
            host.scrollViewWillBeginDragging(host.scrollView)
            host.scrollView.contentOffset = CGPoint(x: 0, y: 0)
            host.scrollViewDidScroll(host.scrollView)

            // Scroll UP through erratic chunk sizes matching real wheel bursts, with a ticking
            // status bar on every frame and two transient unmatched frames injected mid-scroll.
            let upSteps = [13, 3, 6, 4, 8, 1, 4, 2, 6, 3, 6, 10, 5, 7, 2, 9, 11, 4, 8, 6]
            var offset = 0
            var tick = 1
            for step in upSteps {
                offset += step
                tick += 1
                let beforeOffsetY = host.scrollView.contentOffset.y
                host.ingest(frame(scrollOffset: offset, tick: tick, blankAboveBadge: blankAboveBadge))
                // Content offset must advance by exact prepended row height so visible lines stay locked.
                #expect(abs(host.scrollView.contentOffset.y - (beforeOffsetY + CGFloat(step) * 16)) < 0.01)

                // Inject a transient unmatched modal/spinner frame partway through scrolling:
                // it must NOT poison lastLiveRows or corrupt subsequent stitches.
                if tick == 6 || tick == 14 {
                    let glitchBody = (0..<bodyHeight).map { "   loading overlay \($0)   " }
                    host.ingest(Self.makeGrid(
                        screen: .alternate,
                        columns: 60,
                        rows: header + glitchBody + footer(tick: tick + 100),
                        tracksMouse: true))
                }
            }

            // Now scroll partially DOWN and then UP again across already-stitched history.
            for downStep in [6, 10, 8, 12] {
                offset = max(0, offset - downStep)
                tick += 1
                host.ingest(frame(scrollOffset: offset, tick: tick, blankAboveBadge: blankAboveBadge))
            }
            for backUpStep in [5, 9, 7] {
                offset += backUpStep
                tick += 1
                host.ingest(frame(scrollOffset: offset, tick: tick, blankAboveBadge: blankAboveBadge))
            }

            let highestScrollOffset = upSteps.reduce(0, +)
            let expectedStart = totalRows - highestScrollOffset - bodyHeight
            let expectedRows = Array(transcript[expectedStart..<totalRows])
            let actualRows = host.store.bodyRows.map(\.plainText)

            #expect(host.store.pinnedTopRows.count == header.count)
            #expect(host.store.pinnedBottomRows.count == 4)
            #expect(actualRows.count == expectedRows.count)
            #expect(actualRows == expectedRows)
            #expect(!actualRows.contains(where: { $0.contains("↓") || $0.isEmpty }))
        }
    }

    @Test func alternateScreenHealsPreExistingScrollBadgeWhenScrollingDown() {
        let totalRows = 80
        let transcript = (0..<totalRows).map { String(format: "LINE-%03d | content-%03d", $0, $0) }
        let bodyHeight = 20
        let footer = ["────────────", "> ", "status 10%"]

        func frame(scrollOffset: Int) -> CmuxGrid {
            let end = totalRows - scrollOffset
            let start = end - bodyHeight
            var body = Array(transcript[start..<end])
            if scrollOffset > 0 {
                body[body.count - 1] = "                     ↓ \(scrollOffset) lines"
            }
            return Self.makeGrid(screen: .alternate, columns: 60, rows: body + footer, tracksMouse: true)
        }

        // Attach while ALREADY scrolled up 12 lines (so row H-1 initially contains `↓ 12 lines`).
        var store = TerminalRowStore()
        _ = store.ingest(frame(scrollOffset: 12))
        // Scroll DOWN in 3-line steps to the live bottom: the initial `↓ 12 lines` badge must heal!
        for nextOffset in [9, 6, 3, 0] {
            _ = store.ingest(frame(scrollOffset: nextOffset), preserveHistoryOnUnmatched: nextOffset > 0)
        }
        let expected = Array(transcript[(totalRows - 12 - bodyHeight)..<totalRows])
        #expect(store.bodyRows.map(\.plainText) == expected)
    }

    @MainActor
    @Test func alternateScreenDynamicStickyTurnHeaderAppearingMidScrollNeverRepeatsLines() {
        // Reproduces agy's exact layout: no top header at live bottom; once scrolled up,
        // a 2-row sticky turn header (`> /compact` + rule) overlays rows 0..1, can switch
        // text when crossing into an older turn, can grow/shrink height, and sits above a
        // 7-row footer containing ticking Swarm/Agent rows AND a ticking bottom status bar.
        let totalRows = 140
        let transcript = (0..<totalRows).map { String(format: "MSG-%03d | payload line %03d", $0, $0) }
        let viewportRows = 24
        let footerCount = 7
        let baseBodyHeight = viewportRows - footerCount // 17 rows when no sticky header

        func footer(tick: Int) -> [String] {
            [
                "────────────────────────────────────────────────────────────",
                "> ",
                "────────────────────────────────────────────────────────────",
                "Swarm board (active)",
                "  Agent(worker-a) 1h48m\(String(format: "%02d", tick % 60))s",
                "  Agent(worker-b) 0h12m\(String(format: "%02d", (tick + 7) % 60))s",
                "42% | 5h 2% (4h\(String(format: "%02d", 59 - (tick % 50)))m) 7d 37%",
            ]
        }

        func stickyHeader(forScrollOffset offset: Int) -> [String] {
            if offset == 0 { return [] }
            if offset < 25 {
                return [
                    "> /compact",
                    "────────────────────────────────────────────────────────────",
                ]
            }
            if offset < 45 {
                return [
                    "> Fix scrolling repeated lines",
                    "  context subtitle",
                    "────────────────────────────────────────────────────────────",
                ]
            }
            return [
                "> Earlier prompt",
                "────────────────────────────────────────────────────────────",
            ]
        }

        func frame(scrollOffset: Int, tick: Int) -> CmuxGrid {
            let header = stickyHeader(forScrollOffset: scrollOffset)
            let bodyEnd = totalRows - scrollOffset
            // Sticky header overlays the top `header.count` rows of the scroll region while
            // the underlying transcript positions shift uniformly by `scrollOffset`.
            let fullBodyStart = max(0, bodyEnd - baseBodyHeight)
            let fullBody = Array(transcript[fullBodyStart..<bodyEnd])
            var visibleBody = Array(fullBody.dropFirst(header.count))
            if scrollOffset > 0, !visibleBody.isEmpty {
                visibleBody[visibleBody.count - 1] = "                     ↓ \(scrollOffset) lines"
            }
            return Self.makeGrid(
                screen: .alternate,
                columns: 60,
                rows: header + visibleBody + footer(tick: tick),
                tracksMouse: true)
        }

        for stepPattern in [[1, 1, 1, 2, 2, 3, 2, 3, 5, 4, 3, 5, 4, 5, 5, 4],
                            [3, 2, 1, 4, 3, 2, 5, 4, 3, 6, 4, 5, 3, 5]] {
            let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 420, height: CGFloat(viewportRows) * 16))
            host.updateMetrics(
                gridOrigin: .zero,
                cellSize: CGSize(width: 7, height: 16),
                columns: 60,
                rows: viewportRows,
                fontSize: 10,
                fontFamily: nil,
                theme: .default)

            host.ingest(frame(scrollOffset: 0, tick: 0))
            host.scrollViewWillBeginDragging(host.scrollView)
            host.scrollView.contentOffset = CGPoint(x: 0, y: 0)
            host.scrollViewDidScroll(host.scrollView)

            var offset = 0
            var tick = 1
            for step in stepPattern {
                offset += step
                tick += 1
                host.ingest(frame(scrollOffset: offset, tick: tick))
            }

            // Scroll back down to the live bottom so the sticky header disappears (`2 -> 0`).
            while offset > 0 {
                let down = min(offset, 4)
                offset -= down
                tick += 1
                host.ingest(frame(scrollOffset: offset, tick: tick))
            }

            let actualRows = host.store.bodyRows.map(\.plainText)
            #expect(!actualRows.contains(where: { $0.contains("> /compact") }))
            #expect(!actualRows.contains(where: { $0.contains("> Fix scrolling") }))
            #expect(!actualRows.contains(where: { $0.contains("> Earlier prompt") }))
            #expect(!actualRows.contains(where: { $0.contains("────") }))
            #expect(!actualRows.contains(where: { $0.contains("Swarm board") }))
            #expect(!actualRows.contains(where: { $0.contains("↓") }))
            #expect(host.store.pinnedBottomRows.count == footerCount)
            #expect(host.store.pinnedTopRows.isEmpty)

            // Every stored body row must be strictly monotonic transcript lines with zero duplicates.
            let highestOffset = stepPattern.reduce(0, +)
            let expectedTopIndex = totalRows - highestOffset - baseBodyHeight + 2
            let expected = Array(transcript[expectedTopIndex..<totalRows])
            #expect(actualRows == expected)
        }
    }

    @Test func alternateScreenWheelShiftDetectionWorksWhenChromeOutvotesBody() {
        // 2-row sticky top header + 9-row footer = 11 stationary rows vs 9 moving body rows.
        // Plain RowShiftMatcher returns shift(0); detectAlternateScrollShift must detect +2.
        let top = ["> /compact", "────────────────────────────"]
        let bottom = [
            "────────────────────────────",
            "> ",
            "────────────────────────────",
            "Swarm active",
            "  worker-1 running",
            "  worker-2 running",
            "  worker-3 idle",
            "status bar left",
            "42% | 5h 2% 7d 37%",
        ]
        let oldBody = (20..<29).map { "transcript-row-\($0)" }
        let newBody = (18..<27).map { "transcript-row-\($0)" }
        let old = top + oldBody + bottom
        let new = top + newBody + bottom

        #expect(TerminalRowStore.detectAlternateScrollShift(old: old, new: new, maximumShift: 6) == 2)
        #expect(TerminalRowStore.detectAlternateScrollShift(old: new, new: old, maximumShift: 6) == -2)
    }

    @Test func stickyTopHeaderStripsFlushScrollbarOnNarrowerServerGrid() {
        // Reproduces live device logs: localColumns 116, server grid.columns 111, flush ┃/│ at col 110.
        let serverCols = 111
        let localCols = 116
        let rule = String(repeating: "─", count: serverCols - 1)
        let headerRule = TerminalStyledRow(
            runs: [
                TerminalStyledRun(column: 0, width: rule.count, text: rule, style: CmuxGrid.Style()),
                TerminalStyledRun(column: serverCols - 1, width: 1, text: "┃", style: CmuxGrid.Style()),
            ],
            plainText: rule + "┃")
        let key = TerminalRowStore.rowMatchKey(headerRule, columns: serverCols)
        #expect(!key.hasSuffix("┃"))
        #expect(TerminalRowStore.stickyTopHeaderRowCount(in: ["> Fix bug", key, "body 1", "body 2"]) == 2)

        // End-to-end ingest with narrower server grid (111 < 116) and toggling flush scrollbar thumb.
        func makeNarrowGrid(offset: Int, thumbRow: Int) -> CmuxGrid {
            var texts: [String] = ["> Fix bug", rule]
            for i in 0..<10 { texts.append("transcript-row-\(String(format: "%02d", offset + i))") }
            texts += [rule, "> ", rule, "status bar"]
            let rows = texts.enumerated().map { idx, text in
                let thumb = (idx == thumbRow) ? "┃" : "│"
                let padded = text.padding(toLength: serverCols - 1, withPad: " ", startingAt: 0)
                return padded + thumb
            }
            return Self.makeGrid(screen: .alternate, columns: serverCols, rows: rows, tracksMouse: true)
        }

        var store = TerminalRowStore()
        _ = store.ingest(makeNarrowGrid(offset: 20, thumbRow: 1), localColumns: localCols, localRows: 16)
        _ = store.ingest(makeNarrowGrid(offset: 18, thumbRow: 2), localColumns: localCols, localRows: 16)
        #expect(store.pinnedTopRows.count == 2)
        _ = store.ingest(makeNarrowGrid(offset: 16, thumbRow: 1), localColumns: localCols, localRows: 16)
        #expect(store.pinnedTopRows.count == 2)
        _ = store.ingest(makeNarrowGrid(offset: 18, thumbRow: 0), localColumns: localCols, localRows: 16)
        #expect(store.pinnedTopRows.count == 2)
    }

    @Test func stickyTopHeaderRequiresIndentedContinuationsAndIgnoresTranscriptRules() {
        let rule = String(repeating: "─", count: 40)
        // Unrelated `> ` line followed by unindented reply text and a turn rule must NOT match.
        let unindented = [
            "> transcript prompt",
            "unindented reply 1",
            "unindented reply 2",
            "unindented reply 3",
            rule,
            "body 1",
            "body 2",
            "body 3",
        ]
        #expect(TerminalRowStore.stickyTopHeaderRowCount(in: unindented) == 0)

        // Wrapped 4-line prompt with 2-space continuation indentation and rule at row 4 DOES match.
        let wrapped = [
            "> Fix the terminal instability and make",
            "  sure every single text rejection logs",
            "  clearly with the exact failing branch",
            "  and cooldown on auto force-resync",
            rule,
            "body 1",
            "body 2",
            "body 3",
        ]
        #expect(TerminalRowStore.stickyTopHeaderRowCount(in: wrapped) == 5)
    }

    @Test func stickyTopHeaderSkipsTopPaddingOnShorterBottomAlignedAlternateGrid() {
        let rule = String(repeating: "─", count: 40)
        // Reproduces live insecta logs: local 81x39, server 81x37 => 2 empty top padding rows.
        let padded = [
            "",
            "",
            "> Commit and push that",
            rule,
            "Updated docs & photos",
            "body line 1",
            "body line 2",
        ]
        #expect(TerminalRowStore.stickyTopHeaderRowCount(in: padded) == 4)

        let footer = [rule, "> ", rule, "status bar"]
        func makePaddedGrid(offset: Int) -> CmuxGrid {
            var rows = ["> Commit and push that", rule]
            for i in 0..<8 { rows.append("insecta-row-\(String(format: "%02d", offset + i))") }
            rows += footer
            return Self.makeGrid(screen: .alternate, columns: 40, rows: rows, tracksMouse: true)
        }
        var store = TerminalRowStore()
        _ = store.ingest(makePaddedGrid(offset: 20), localColumns: 40, localRows: 16)
        _ = store.ingest(makePaddedGrid(offset: 18), localColumns: 40, localRows: 16)
        _ = store.ingest(makePaddedGrid(offset: 16), localColumns: 40, localRows: 16)
        #expect(store.pinnedTopRows.count == 4)
        let leaked = store.bodyRows.filter { $0.plainText.contains("> Commit and push that") }
        #expect(leaked.isEmpty)
    }

    @Test func stickyTopHeaderSurvivesScrollDownTurnSwitchMatchingBody() {
        let rule = String(repeating: "─", count: 40)
        let footer = [rule, "> ", rule, "status bar"]
        let old = ["> promptA", rule, "line 1", "line 2", "> promptB", rule, "line 3", "line 4", "line 5", "line 6"] + footer
        let mid = ["> promptA", rule, "line 0", "line 1", "line 2", "> promptB", rule, "line 3", "line 4", "line 5"] + footer
        let switched = ["> promptB", rule, "line 3", "line 4", "line 5", "line 6", "line 7", "line 8", "line 9", "line 10"] + footer
        var store = TerminalRowStore()
        _ = store.ingest(Self.makeGrid(screen: .alternate, columns: 40, rows: old, tracksMouse: true))
        _ = store.ingest(Self.makeGrid(screen: .alternate, columns: 40, rows: mid, tracksMouse: true))
        #expect(store.pinnedTopRows.count == 2)
        _ = store.ingest(Self.makeGrid(screen: .alternate, columns: 40, rows: switched, tracksMouse: true))
        #expect(store.pinnedTopRows.count == 2)
    }

    @MainActor @Test func alternateScreenTwoRowShiftAndTranscriptRulesKeepPinnedBandsIntact() {
        // Exact agy footer shape from Build 61 regression: three identical horizontal rules
        // spaced 2 rows apart (N-7, N-5, N-3) with ticking Swarm (N-4) and usage (N-1) rows,
        // PLUS real horizontal rules inside the transcript body itself.
        let rule = "────────────────────────────────────────────────────────────"
        let totalRows = 80
        let transcript: [String] = (0..<totalRows).map { i in
            (i % 11 == 5) ? rule : "agy-transcript-line-\(String(format: "%03d", i))"
        }
        let footerCount = 7
        let viewportRows = 24
        let baseBodyHeight = viewportRows - footerCount

        func footer(tick: Int) -> [String] {
            [
                rule,
                "> ",
                rule,
                "  • Swarm(STQ) · \(420 + tick) posts · alt+s board",
                rule,
                "mlx-kernel (main) | auto | Gemini 4 Neon (High)",
                "11% | 5h 0% (4h\(String(format: "%02d", 59 - (tick % 50)))m) 7d 43%",
            ]
        }

        func frame(scrollOffset: Int, tick: Int) -> CmuxGrid {
            let header: [String] = scrollOffset > 0 ? ["> /compact", rule] : []
            let bodyEnd = totalRows - scrollOffset
            let fullBodyStart = max(0, bodyEnd - baseBodyHeight)
            let fullBody = Array(transcript[fullBodyStart..<bodyEnd])
            var visibleBody = Array(fullBody.dropFirst(header.count))
            if scrollOffset > 0, !visibleBody.isEmpty {
                visibleBody[visibleBody.count - 1] = "                     ↓ \(scrollOffset) lines"
            }
            return Self.makeGrid(
                screen: .alternate,
                columns: 60,
                rows: header + visibleBody + footer(tick: tick),
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 420, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 7, height: 16),
            columns: 60,
            rows: viewportRows,
            fontSize: 10,
            fontFamily: nil,
            theme: .default)

        host.ingest(frame(scrollOffset: 0, tick: 0))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: 0)
        host.scrollViewDidScroll(host.scrollView)

        // Start with a 2-row shift (which matches the 2-row spacing between footer rules N-7, N-5, N-3).
        var offset = 0
        var tick = 1
        for step in [2, 2, 2, 3, 2, 2, 4, 2, 3, 2, 2, 2] {
            offset += step
            tick += 1
            host.ingest(frame(scrollOffset: offset, tick: tick))
            #expect(host.store.pinnedBottomRows.count == footerCount)
            if tick >= 3 {
                #expect(host.store.pinnedTopRows.count == 2)
            }
        }

        // Jump straight back down while contentOffset.y == 0 so pinnedTopRows shrinks `2 -> 0`:
        // contentOffset.y must never become negative (no blank top overscroll gap).
        host.scrollView.contentOffset = CGPoint(x: 0, y: 0)
        while offset > 0 {
            let down = min(offset, 2)
            offset -= down
            tick += 1
            host.ingest(frame(scrollOffset: offset, tick: tick))
            #expect(host.scrollView.contentOffset.y >= 0)
        }

        let actualRows = host.store.bodyRows.map(\.plainText)
        #expect(!actualRows.contains(where: { $0.contains("> /compact") }))
        #expect(!actualRows.contains(where: { $0.contains("Swarm(STQ)") }))
        #expect(host.store.pinnedBottomRows.count == footerCount)
        #expect(host.store.pinnedTopRows.isEmpty)

        let highestOffset = [2, 2, 2, 3, 2, 2, 4, 2, 3, 2, 2, 2].reduce(0, +)
        let expectedTopIndex = totalRows - highestOffset - baseBodyHeight + 2
        #expect(actualRows == Array(transcript[expectedTopIndex..<totalRows]))
    }

    @Test func renderVisibleTilesDoesNotCrashWhenResizeShrinksBodyBelowCurrentOffset() {
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 480))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: 30,
            fontSize: 10,
            fontFamily: nil,
            theme: .default)

        // Populate a deep primary scrollback buffer (~200 rows) and scroll far down.
        let deepScrollback = (0..<170).map { "scrollback line \($0)" }
        let liveRows = (170..<200).map { "live line \($0)" }
        host.ingest(Self.makeGrid(screen: .primary, columns: 48, rows: liveRows, scrollback: deepScrollback))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: 2_400)
        host.scrollViewDidScroll(host.scrollView)

        // Simulate a rotation/resize that shrinks from 200 rows down to a small screen while offset is still 2400.
        let smallRows = (0..<12).map { "small line \($0)" }
        host.ingest(Self.makeGrid(screen: .primary, columns: 80, rows: smallRows, scrollback: []))
        #expect(host.store.bodyRows.count <= 30)
        #expect(host.scrollView.contentOffset.y >= 0)
    }

    @Test func claudeCodeStickyPromptAndTallFooterNeverRepeatDuringScroll() {
        let totalRows = 140
        let viewportRows = 36
        let footerCount = 10
        let baseBodyHeight = viewportRows - footerCount
        let transcript = (0..<totalRows).map { idx in
            String(format: "CC%03d  body content row %03d", idx, idx)
        }

        func footer(tick: Int) -> [String] {
            [
                "https://github.com/org/repo/pull/909   ✓9 ×0 ●1  changes requested   [-]",
                "✦ Heads up · Status notice line 1",
                "  1: Learn more   2: Knew this already   0: Dismiss",
                "  new task? /clear to save 151.3k tokens · ✓ Update installed",
                String(repeating: "─", count: 72),
                "❯",
                String(repeating: "─", count: 72),
                " .../repo  main ?! +/-  v24.18.1  14:\(String(format: "%02d", tick % 60))",
                " Opus 5.5  [####....] 15%  7d 90% (1d8h)",
                " ▸▸ auto mode on (shift+tab to cycle)",
            ]
        }

        func frame(scrollOffset: Int, tick: Int) -> CmuxGrid {
            // Claude Code sticky 2-row prompt appears once scrolled up into a turn.
            let sticky: [String] = scrollOffset >= 3
                ? [
                    "❯ ok. I believe we've migrated it. take a look",
                    "❯ ok. I believe we've migrated it. take a look",
                ]
                : []
            let bodyEnd = totalRows - scrollOffset
            let fullStart = max(0, bodyEnd - baseBodyHeight)
            let visibleBody = Array(transcript[fullStart..<bodyEnd].dropFirst(sticky.count))
            return Self.makeGrid(
                screen: .alternate,
                columns: 72,
                rows: sticky + visibleBody + footer(tick: tick),
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 460, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 6.4, height: 16),
            columns: 72,
            rows: viewportRows,
            fontSize: 10,
            fontFamily: nil,
            theme: .default)

        host.ingest(frame(scrollOffset: 0, tick: 0))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = .zero
        host.scrollViewDidScroll(host.scrollView)

        var offset = 0
        var tick = 1
        for step in [3, 3, 3, 3, 3, 3, 3, 3, 3, 3] {
            offset += step
            tick += 1
            host.ingest(frame(scrollOffset: offset, tick: tick))
            #expect(host.store.pinnedBottomRows.count == footerCount)
            if tick >= 3 {
                #expect(host.store.pinnedTopRows.count == 2)
            }
        }

        let bodyTexts = host.store.bodyRows.map(\.plainText)
        let stickyCount = bodyTexts.filter { $0.contains("ok. I believe we've migrated it") }.count
        #expect(stickyCount == 0)
        #expect(!bodyTexts.contains(where: { $0.contains("Opus 5.5") }))
    }

    @Test("Composite spinner and right-aligned scroll counter row stays pinned instead of leaking into history")
    func compositeSpinnerScrollBadgeStaysPinnedOutOfHistory() {
        #expect(
            TerminalRowStore.isTransientScrollIndicator(
                "⠏ 5/6 steps · Running command... 8s                    ↓ 51 lines"))
        #expect(
            TerminalRowStore.isTransientScrollIndicator(
                "⠋ 5/6 steps · Running command... 9s ↓ 4 lines"))
        #expect(
            !TerminalRowStore.isTransientScrollIndicator(
                "Normal transcript prose discussing ↓ arrows in markdown"))

        let transcript = (0..<80).map { "transcript line \($0) with substantive output payload" }
        let spinners = ["⠏", "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦"]
        let viewportRows = 24
        let staticFooter = [
            String(repeating: "─", count: 72),
            "> ",
            String(repeating: "─", count: 72),
            "● [18:02:14] 1m 30s timer running",
            "workspace (main) | auto | model | 16% | 1 agent",
        ]
        let bodyHeight = viewportRows - staticFooter.count - 1

        func frame(scrollUp: Int, tick: Int) -> CmuxGrid {
            let bottomIndex = transcript.count - scrollUp
            let topIndex = max(0, bottomIndex - bodyHeight)
            let visibleBody = Array(transcript[topIndex..<bottomIndex])
            let spinner = spinners[tick % spinners.count]
            let left = "\(spinner) 5/6 steps · Running command... \(tick)s"
            let statusRow: String
            if scrollUp > 0 {
                let right = "↓ \(scrollUp) lines"
                let pad = max(2, 72 - left.count - right.count)
                statusRow = left + String(repeating: " ", count: pad) + right
            } else {
                statusRow = left
            }
            return Self.makeGrid(
                screen: .alternate,
                columns: 72,
                rows: visibleBody + [statusRow] + staticFooter,
                tracksMouse: true)
        }

        var store = TerminalRowStore(maxRows: 500)
        store.ingest(frame(scrollUp: 0, tick: 0))
        for (idx, scrollUp) in [4, 13, 21, 34, 47, 51].enumerated() {
            store.ingest(frame(scrollUp: scrollUp, tick: idx + 1))
            #expect(store.pinnedBottomRows.count == staticFooter.count + 1)
        }

        let bodyTexts = store.bodyRows.map(\.plainText)
        #expect(!bodyTexts.contains(where: { $0.contains("5/6 steps") }))
        #expect(!bodyTexts.contains(where: { $0.contains("↓ ") }))
    }

    @Test("Alternate-screen remote terminal follows phone scroll down and catches up to live bottom")
    func alternateScreenRemoteTerminalFollowsPhoneScrollDownAndCatchesUpToLiveBottom() async {
        let viewportRows = 20
        let footer = ["────────────", "> prompt"]
        let bodyHeight = viewportRows - footer.count
        let transcript = (0..<90).map { "line \($0) payload text" }

        func frame(scrollUp: Int) -> CmuxGrid {
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            return Self.makeGrid(
                screen: .alternate,
                columns: 48,
                rows: Array(transcript[top..<bottom]) + footer,
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        var remoteScrollUp = 0
        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        // Start at live bottom, then scroll up 30 rows so Mac and phone are both at the top of the 30-row history.
        host.ingest(frame(scrollUp: 0))
        host.scrollViewWillBeginDragging(host.scrollView)
        for step in stride(from: 3, through: 30, by: 3) {
            remoteScrollUp = step
            host.ingest(frame(scrollUp: remoteScrollUp))
            host.scrollView.contentOffset = .zero
        }
        #expect(host.store.distanceFromLiveBottom == 30)
        #expect(host.store.liveWindowStart == 0)
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)

        // Scroll partway down (row 15 of 30) on the phone.
        requests.removeAll()
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: 15 * 16)
        host.scrollViewDidScroll(host.scrollView)
        // Must immediately ask Mac to scroll down mid-canvas (not only at the bottom edge).
        #expect(requests.last?.older == false)
        #expect((requests.last?.lines ?? 0) >= 1)

        // Now jump all the way to the bottom on the phone and simulate Mac catching up in 6-row chunks
        // driven automatically by incoming frames / catch-up ticks without further user dragging!
        host.onRequestRemoteScroll = { [weak host] older, lines in
            requests.append((older, lines))
            guard !older, remoteScrollUp > 0 else { return }
            remoteScrollUp = max(0, remoteScrollUp - lines * 3)
            Task { @MainActor in
                host?.ingest(frame(scrollUp: remoteScrollUp))
            }
        }
        host.scrollView.contentOffset = CGPoint(x: 0, y: host.maxOffsetY)
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)

        let deadline = ContinuousClock.now + .seconds(2)
        while (host.store.distanceFromLiveBottom > 0 || !host.isHidden), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(remoteScrollUp == 0)
        #expect(host.store.distanceFromLiveBottom == 0)
        #expect(host.isHidden)
        #expect(!host.isViewingHistory)
    }

    @Test("Downward scroll indicator parser extracts agy line counts and ignores non-badges")
    func downwardScrollIndicatorLinesParsesAgyIndicators() {
        #expect(TerminalRowStore.downwardScrollIndicatorLines("                     ↓ 51 lines") == 51)
        #expect(TerminalRowStore.downwardScrollIndicatorLines("⠏ 5/6 steps · Running command... 8s     ↓ 12 lines") == 12)
        #expect(TerminalRowStore.downwardScrollIndicatorLines("↓ 1 line") == 1)
        #expect(TerminalRowStore.downwardScrollIndicatorLines("↓ Scroll to bottom") == 1)
        #expect(TerminalRowStore.downwardScrollIndicatorLines("↑ 5 lines") == nil)
        #expect(TerminalRowStore.downwardScrollIndicatorLines("Normal transcript prose discussing ↓ arrows in markdown") == nil)
    }

    @MainActor
    @Test("Pulling past bottom on an already scrolled-up agy pane drives remote scroll down even when maxY is zero")
    func alternateScreenBottomRubberBandDrivesScrolledUpAgyDown() async {
        let viewportRows = 20
        let footer = ["────────────", "> prompt"]
        let bodyHeight = viewportRows - footer.count
        let transcript = (0..<80).map { "agy-row-\(String(format: "%03d", $0)) content payload" }

        func frame(scrollUp: Int) -> CmuxGrid {
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            var body = Array(transcript[top..<bottom])
            if scrollUp > 0 {
                body[body.count - 1] = "                     ↓ \(scrollUp) lines"
            }
            return Self.makeGrid(
                screen: .alternate,
                columns: 48,
                rows: body + footer,
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        // Attach while agy is ALREADY scrolled up 18 lines on the Mac (maxOffsetY == 0, distanceFromLiveBottom == 0).
        var remoteScrollUp = 18
        host.ingest(frame(scrollUp: remoteScrollUp))
        #expect(host.maxOffsetY == 0)
        #expect(host.store.distanceFromLiveBottom == 0)
        #expect(host.store.remoteScrollBackLines == 18)

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { [weak host] older, lines in
            requests.append((older, lines))
            guard !older, remoteScrollUp > 0 else { return }
            remoteScrollUp = max(0, remoteScrollUp - lines * 3)
            Task { @MainActor in
                host?.ingest(frame(scrollUp: remoteScrollUp))
            }
        }

        // Rubber-band pull past the bottom edge must send wheel-down (older: false) and catch all the way up.
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: 12)
        host.scrollViewDidScroll(host.scrollView)
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)

        let deadline = ContinuousClock.now + .seconds(2)
        while (remoteScrollUp > 0 || host.store.remoteScrollBackLines != nil), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(requests.contains(where: { !$0.older && $0.lines >= 1 }))
        #expect(!requests.contains(where: { $0.older }))
        #expect(remoteScrollUp == 0)
        #expect(host.store.remoteScrollBackLines == nil)
    }

    @MainActor
    @Test("Dragging downward across small stitched history never fires upward older prefetch")
    func alternateScreenDownwardDragOnSmallHistoryNeverPrefetchesOlder() {
        let viewportRows = 20
        let footer = ["────────────", "> prompt"]
        let bodyHeight = viewportRows - footer.count
        let transcript = (0..<60).map { "small-hist-\(String(format: "%03d", $0)) text" }

        func frame(scrollUp: Int) -> CmuxGrid {
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            return Self.makeGrid(
                screen: .alternate,
                columns: 48,
                rows: Array(transcript[top..<bottom]) + footer,
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        // Stitch only 4 rows above live bottom so maxOffsetY (64 pt) <= topThreshold (8 * 16 = 128 pt).
        host.ingest(frame(scrollUp: 0))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.ingest(frame(scrollUp: 4))
        host.scrollView.contentOffset = .zero
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)
        #expect(host.maxOffsetY == 64)

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        // Drag DOWNWARD from y = 0 toward y = 64: must NEVER send `older: true`.
        host.scrollViewWillBeginDragging(host.scrollView)
        for y in stride(from: CGFloat(8), through: CGFloat(64), by: 8) {
            host.scrollView.contentOffset = CGPoint(x: 0, y: y)
            host.scrollViewDidScroll(host.scrollView)
        }
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)

        #expect(!requests.contains(where: { $0.older }))
        #expect(requests.contains(where: { !$0.older }))
    }

    @MainActor
    @Test("Unmatched live-bottom frame while settled at phone bottom resets cleanly instead of freezing stale history")
    func alternateScreenUnmatchedLiveBottomFrameResetsInsteadOfFreezing() {
        let viewportRows = 20
        let footer = ["────────────", "> prompt"]
        let bodyHeight = viewportRows - footer.count
        let oldTranscript = (0..<60).map { "old-line-\(String(format: "%03d", $0))" }
        let brandNewTranscript = (100..<(100 + bodyHeight)).map { "brand-new-stream-\($0)" }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        // Scroll up 10 lines into old history, then drag all the way to the phone bottom.
        host.ingest(Self.makeGrid(
            screen: .alternate, columns: 48,
            rows: Array(oldTranscript[(60 - bodyHeight)..<60]) + footer, tracksMouse: true))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.ingest(Self.makeGrid(
            screen: .alternate, columns: 48,
            rows: Array(oldTranscript[(50 - bodyHeight)..<50]) + footer, tracksMouse: true))
        host.scrollView.contentOffset = CGPoint(x: 0, y: host.maxOffsetY)
        host.scrollViewDidScroll(host.scrollView)
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)
        #expect(host.store.distanceFromLiveBottom == 10)

        // Now agy streams completely new output (0 overlap with oldTranscript) at the live bottom.
        host.ingest(Self.makeGrid(
            screen: .alternate, columns: 48,
            rows: brandNewTranscript + footer, tracksMouse: true))

        #expect(host.store.distanceFromLiveBottom == 0)
        // After an unmatched reset, activeBands is cleared until the next scrolling frame
        // re-establishes stationary chrome, so bodyRows holds the full live frame cleanly.
        #expect(host.store.bodyRows.map(\.plainText) == brandNewTranscript + footer)
        #expect(host.isHidden)
    }

    @MainActor
    @Test("scrollToLiveBottom drives agy down past remoteScrollBackLines badge until cleared")
    func scrollToLiveBottomClearsRemoteScrollBackIndicator() async {
        let viewportRows = 20
        let footer = ["────────────", "> prompt"]
        let bodyHeight = viewportRows - footer.count
        let transcript = (0..<80).map { "jump-row-\(String(format: "%03d", $0))" }

        func frame(scrollUp: Int) -> CmuxGrid {
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            var body = Array(transcript[top..<bottom])
            if scrollUp > 0 {
                body[body.count - 1] = "                     ↓ \(scrollUp) lines"
            }
            return Self.makeGrid(
                screen: .alternate, columns: 48, rows: body + footer, tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        var remoteScrollUp = 15
        host.ingest(frame(scrollUp: remoteScrollUp))
        #expect(host.store.remoteScrollBackLines == 15)

        host.onRequestRemoteScroll = { [weak host] older, lines in
            guard !older, remoteScrollUp > 0 else { return }
            remoteScrollUp = max(0, remoteScrollUp - lines * 3)
            Task { @MainActor in
                host?.ingest(frame(scrollUp: remoteScrollUp))
            }
        }

        host.scrollToLiveBottom()
        let deadline = ContinuousClock.now + .seconds(2)
        while (remoteScrollUp > 0 || host.store.remoteScrollBackLines != nil), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(remoteScrollUp == 0)
        #expect(host.store.remoteScrollBackLines == nil)
    }

    @MainActor
    @Test("agy first scroll-up pins sticky prompt header immediately and crossing matching in-transcript prompt never collapses bands")
    func agyStickyPromptHeaderFirstScrollAndTurnBoundaryCrossingNeverMangle() {
        let rule = String(repeating: "─", count: 60)
        let promptA = "> First user prompt in agy session"
        let promptB = "> we're constantly hitting permission prompts on rsync"
        let footer = [
            rule,
            "> ",
            rule,
            "● [14:28:33] 4m timer running",
            "sigint | Kevin (main) | auto | Neon (H) | 50%",
        ]
        let viewportRows = 22
        let baseBodyHeight = viewportRows - footer.count // 17 rows

        // Build a realistic 2-turn transcript where `promptB` sits inside the transcript body
        // with a horizontal rule ABOVE it (exact agy layout).
        var transcript: [String] = []
        transcript.append(promptA)
        for i in 0..<24 {
            transcript.append("turn-A output line \(String(format: "%02d", i))")
        }
        transcript.append("")
        transcript.append(rule)
        let promptBIndex = transcript.count
        transcript.append(promptB)
        transcript.append("")
        for i in 0..<30 {
            transcript.append("turn-B output line \(String(format: "%02d", i))")
        }

        func frame(scrollOffset: Int, withScrollbar: Bool = true) -> CmuxGrid {
            let bodyEnd = transcript.count - scrollOffset
            let fullStart = max(0, bodyEnd - baseBodyHeight)
            let stickyPrompt: String?
            if scrollOffset == 0 {
                stickyPrompt = nil
            } else if fullStart > promptBIndex {
                stickyPrompt = promptB
            } else {
                stickyPrompt = promptA
            }
            let header: [String] = stickyPrompt.map { [$0, rule] } ?? []
            var visibleBody = Array(transcript[fullStart..<bodyEnd].dropFirst(header.count))
            if scrollOffset > 0, !visibleBody.isEmpty {
                visibleBody[visibleBody.count - 1] = "                                         ↓ \(scrollOffset) lines"
            }
            let scrollRegion = header + visibleBody
            // Paint a moving right-edge scrollbar thumb (`┃` vs `│`) at column 63 (like agy).
            let thumbTop = max(0, min(scrollRegion.count - 4, (scrollRegion.count - 4) * max(0, 40 - scrollOffset) / 40))
            let decoratedRegion: [String] = scrollRegion.enumerated().map { idx, row in
                guard withScrollbar else { return row }
                let pad = max(1, 63 - row.count)
                let glyph = (thumbTop..<(thumbTop + 4)).contains(idx) ? "┃" : "│"
                return row + String(repeating: " ", count: pad) + glyph
            }
            return Self.makeGrid(
                screen: .alternate,
                columns: 64,
                rows: decoratedRegion + footer,
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 420, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 6.5, height: 16),
            columns: 64,
            rows: viewportRows,
            fontSize: 10,
            fontFamily: nil,
            theme: .default)

        // Frame 0: live bottom.
        host.ingest(frame(scrollOffset: 0))
        host.scrollViewWillBeginDragging(host.scrollView)

        // Single first upward scroll (+3): sticky header must pin IMMEDIATELY on Frame 1,
        // never leaking `> we're constantly hitting...` or `────` into `bodyRows`.
        host.ingest(frame(scrollOffset: 3))
        #expect(host.store.pinnedTopRows.count == 2)
        #expect(host.store.pinnedBottomRows.count == footer.count)
        let afterFirstScroll = host.store.bodyRows.map { TerminalRowStore.rowMatchKey($0, columns: 64) }
        #expect(!afterFirstScroll.contains(promptB))
        #expect(!afterFirstScroll.contains(where: { $0.contains("↓") }))

        // Scroll UP right across `promptBIndex` (where `old[0] == promptB` matches `new[k] == promptB`!)
        // and verify `pinnedTopRows` NEVER collapses from 2 to 0 and `bodyRows` stays exact.
        var offset = 3
        while offset < 36 {
            offset += 3
            host.ingest(frame(scrollOffset: offset))
            #expect(host.store.pinnedTopRows.count == 2)
            #expect(host.store.pinnedBottomRows.count == footer.count)
            let bodyKeys = host.store.bodyRows.map { TerminalRowStore.rowMatchKey($0, columns: 64) }
            #expect(!bodyKeys.contains(where: { $0.contains("↓") }))
            // `promptB` may appear at most once (its real in-transcript line), never duplicated by sticky chrome.
            #expect(bodyKeys.filter { $0 == promptB }.count <= 1)
        }

        // Scroll DOWN right back across `promptBIndex` (where `old[k] == promptB` matches `new[0] == promptB`!)
        // all the way to live bottom (`offset == 0`).
        while offset > 0 {
            offset = max(0, offset - 3)
            host.ingest(frame(scrollOffset: offset))
            if offset > 0 {
                #expect(host.store.pinnedTopRows.count == 2)
            } else {
                #expect(host.store.pinnedTopRows.isEmpty)
            }
            #expect(host.store.pinnedBottomRows.count == footer.count)
        }

        let finalKeys = host.store.bodyRows.map { TerminalRowStore.rowMatchKey($0, columns: 64) }
        let expectedTop = transcript.count - 36 - baseBodyHeight + 2
        #expect(finalKeys == Array(transcript[expectedTop..<transcript.count]))
    }

    @Test("Pre-existing or newly appended ↓ NN lines scroll indicator never leaks into bodyRows")
    func agyDownwardScrollIndicatorNeverStaysInBodyRowsOnUpOrDownScroll() {
        let rule = String(repeating: "─", count: 52)
        let footer = [rule, "> ", "sigint | Kevin | 50%"]
        let viewportRows = 20
        let baseBodyHeight = viewportRows - footer.count
        let transcript = (0..<80).map { "transcript-row-\(String(format: "%03d", $0))" }

        func frame(scrollOffset: Int) -> CmuxGrid {
            let bodyEnd = transcript.count - scrollOffset
            let fullStart = max(0, bodyEnd - baseBodyHeight)
            let header = scrollOffset > 0 ? ["> earlier prompt", rule] : []
            var visibleBody = Array(transcript[fullStart..<bodyEnd].dropFirst(header.count))
            if scrollOffset > 0, !visibleBody.isEmpty {
                visibleBody[visibleBody.count - 1] = "                             ↓ \(scrollOffset) lines"
            }
            return Self.makeGrid(
                screen: .alternate,
                columns: 56,
                rows: header + visibleBody + footer,
                tracksMouse: true)
        }

        // Attach while ALREADY scrolled up 24 lines, then scroll UP 6 lines, then DOWN 9 lines
        // (appending unseen rows while `↓ NN lines` is still visible), then UP 3 lines again.
        var store = TerminalRowStore()
        _ = store.ingest(frame(scrollOffset: 24))
        #expect(store.remoteScrollBackLines == 24)
        #expect(!store.bodyRows.contains(where: { $0.plainText.contains("↓") }))

        for nextOffset in [27, 30, 27, 21, 15, 18] {
            _ = store.ingest(frame(scrollOffset: nextOffset), preserveHistoryOnUnmatched: true)
            #expect(store.remoteScrollBackLines == nextOffset)
            #expect(!store.bodyRows.contains(where: { $0.plainText.contains("↓") }))
            #expect(!store.bodyRows.contains(where: { $0.plainText.contains("> earlier prompt") }))
        }
    }

    @Test("agy expanded todo list + queued message resize never duplicates checklist or freezes top rows")
    func agyTodoListAndQueuedMessageResizeNeverBreaksScrolling() {
        let rule = String(repeating: "─", count: 78)
        let viewportRows = 30
        let transcript = (0..<80).map { "transcript line \(String(format: "%02d", $0)) with real command output" }

        func dock(
            tick: Int,
            scrollUp: Int,
            activeStep: Int,
            queuedLines: [String]
        ) -> [String] {
            let spinners = ["⣿", "⣷", "⣯", "⣟", "⡿", "⢿", "⣻", "⣽"]
            let spinner = spinners[tick % spinners.count]
            let left = "\(spinner)  \(activeStep)/5 steps · Executing the six-arm palindrome configuration... \(tick)s"
            let header: String
            if scrollUp > 0 {
                let right = "↓ \(scrollUp) lines"
                let pad = max(2, 78 - left.count - right.count)
                header = left + String(repeating: " ", count: pad) + right
            } else {
                header = left
            }
            let stepTitles = [
                "Build and install Round 8C fix",
                "Run Round 8C TP4 and TP2 palindromes",
                "Anti-slop cleanup and diff trim",
                "Run cold verifier panel and promotion gates",
                "Deploy live, update Nix and open PRs",
            ]
            let steps: [String] = stepTitles.enumerated().map { idx, title in
                let glyph = idx < activeStep ? "✓" : (idx == activeStep ? "●" : "○")
                return idx == 0 ? "  └ \(glyph) \(title)" : "    \(glyph) \(title)"
            }
            return [header] + steps + queuedLines + [
                rule,
                "> Let's not distract this session so after you report we will have an agent do",
                rule,
                "personal │ prefill-opt (main) │ auto │ Neon (H) │ 14% │ 5h 2%",
            ]
        }

        func frame(
            scrollUp: Int,
            tick: Int,
            activeStep: Int = 0,
            queuedLines: [String] = ["▸ Can we start preparing PRs ..."]
        ) -> CmuxGrid {
            let footer = dock(tick: tick, scrollUp: scrollUp, activeStep: activeStep, queuedLines: queuedLines)
            let bodyHeight = viewportRows - footer.count
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            return Self.makeGrid(
                screen: .alternate,
                columns: 80,
                rows: Array(transcript[top..<bottom]) + footer,
                tracksMouse: true)
        }

        var store = TerminalRowStore(maxRows: 500)
        // Frame 0: live bottom with 5-step todo list (11-row dock).
        _ = store.ingest(frame(scrollUp: 0, tick: 10))
        // Even before the first scroll, preferredRemoteScrollRow must aim into the transcript
        // body above the expanded todo list (rows 0..<19), not into the dock.
        let initialTarget = store.preferredRemoteScrollRow
        #expect(initialTarget != nil)
        #expect((initialTarget ?? viewportRows) < viewportRows - 11)

        // Scroll up 32 lines while spinner, timer, and `↓ NN lines` mutate every frame.
        var tick = 11
        for scrollUp in [4, 10, 18, 26, 32] {
            tick += 1
            _ = store.ingest(frame(scrollUp: scrollUp, tick: tick), preserveHistoryOnUnmatched: true)
            #expect(store.pinnedTopRows.isEmpty)
            #expect(store.pinnedBottomRows.count == 11)
        }

        // Now queued message expands from 1 row (`▸ Can we start...`) to 2 rows
        // (`▸ Let's not distract...` + `  └ Sending to agent...`) while scrolled up at 32 lines
        // AND keeping the top of the transcript anchored (same body top, 1 fewer visible body row).
        let beforeDockGrow = frame(scrollUp: 32, tick: 23, activeStep: 0, queuedLines: [
            "▸ Can we start preparing PRs ...",
        ])
        let afterDockGrowRows: [String] = {
            let footer = dock(tick: 12, scrollUp: 32, activeStep: 0, queuedLines: [
                "▸ Let's not distract this session so after you report we will have an agent do",
                "  └ Sending to agent...",
            ])
            let bodyHeight = viewportRows - footer.count // 18 rows (down from 19)
            let prevBodyHeight = viewportRows - 11 // 19 rows
            let top = transcript.count - 32 - prevBodyHeight
            return Array(transcript[top..<(top + bodyHeight)]) + footer
        }()
        let afterDockGrow = Self.makeGrid(
            screen: .alternate,
            columns: 80,
            rows: afterDockGrowRows,
            tracksMouse: true)

        // Direct shift check must NOT mistake the 5 shifting todo rows for a `-1` transcript scroll.
        let oldKeys = (0..<viewportRows).map { r in
            beforeDockGrow.rowSpans.filter { $0.row == r }.map(\.text).joined()
        }
        #expect(TerminalRowStore.detectAlternateScrollShift(old: oldKeys, new: afterDockGrowRows, maximumShift: 6) == nil)

        _ = store.ingest(beforeDockGrow, preserveHistoryOnUnmatched: true)
        _ = store.ingest(afterDockGrow, preserveHistoryOnUnmatched: true)
        #expect(store.pinnedTopRows.isEmpty)
        #expect(store.pinnedBottomRows.count == 12)

        // Advance active step (`● -> ✓`, `○ -> ●`) while scrolling down and back up.
        _ = store.ingest(
            frame(scrollUp: 24, tick: 13, activeStep: 1, queuedLines: [
                "▸ Let's not distract this session so after you report we will have an agent do",
                "  └ Sending to agent...",
            ]),
            preserveHistoryOnUnmatched: true)
        #expect(store.pinnedTopRows.isEmpty)
        #expect(store.pinnedBottomRows.count == 12)

        // Collapse todo list completely back to plain 4-row input footer while scrolling down.
        let plainFooter = [
            rule,
            "> ",
            rule,
            "personal │ prefill-opt (main) │ auto │ Neon (H) │ 14% │ 5h 2%",
        ]
        let collapsedBodyHeight = viewportRows - plainFooter.count
        let collapsedBottom = transcript.count - 12
        let collapsedTop = max(0, collapsedBottom - collapsedBodyHeight)
        _ = store.ingest(
            Self.makeGrid(
                screen: .alternate,
                columns: 80,
                rows: Array(transcript[collapsedTop..<collapsedBottom]) + plainFooter,
                tracksMouse: true),
            preserveHistoryOnUnmatched: true)
        #expect(store.pinnedTopRows.isEmpty)
        #expect(store.pinnedBottomRows.count == plainFooter.count)

        let bodyTexts = store.bodyRows.map(\.plainText)
        #expect(!bodyTexts.contains(where: { $0.contains("0/5 steps") || $0.contains("1/5 steps") }))
        #expect(!bodyTexts.contains(where: { $0.contains("Build and install Round 8C fix") }))
        #expect(!bodyTexts.contains(where: { $0.contains("Can we start preparing PRs") }))
        #expect(!bodyTexts.contains(where: { $0.contains("Sending to agent") }))
        #expect(!bodyTexts.contains(where: { $0.contains("↓ ") }))
    }

    @Test("bottomInputDock ignores transcript bullets and Thought lines above the input rule")
    func bottomInputDockDoesNotSwallowTranscriptBullets() {
        let rule = String(repeating: "─", count: 60)
        let rows = [
            "transcript line 0",
            "transcript line 1",
            "▸ Thought for 18s, 953 tokens",
            "  • First bullet in assistant prose",
            "  ○ Second bullet in assistant prose",
            rule,
            "> ",
            rule,
            "personal │ prefill-opt (main) │ auto │ 14%",
        ]
        let dock = TerminalRowStore.bottomInputDock(in: rows)
        #expect(dock != nil)
        #expect(dock?.ruleRow == 5)
        #expect(dock?.rowCount == 4)
        #expect(dock?.hasLiveDock == false)
    }

    @MainActor
    @Test("Pulling past bottom when already at live bottom sends zero remote scroll events and blocks downward pan")
    func pullingPastBottomAtLiveBottomSendsNothingAndBlocksDownwardPan() {
        let viewportRows = 24
        let footer = ["────────────", "> prompt"]
        let bodyHeight = viewportRows - footer.count
        let rows = (0..<bodyHeight).map { "live-row-\($0)" } + footer
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        host.ingestLive(Self.makeGrid(screen: .alternate, columns: 48, rows: rows, tracksMouse: true))
        // Even with a deferred pendingLiveGrid at live bottom, pan gate reports nothing below.
        #expect(host.isAtLiveBottomWithNothingBelowForPan())

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        // Pull past the bottom edge while already at live bottom: must send ZERO remote scroll events.
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: host.maxOffsetY + 24)
        host.scrollViewDidScroll(host.scrollView)
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)
        #expect(requests.isEmpty)

        // When pendingLiveGrid reports remoteScrollBackLines (Mac is scrolled up), pan gate allows downward scroll.
        var scrolledUpRows = (0..<bodyHeight).map { "old-row-\($0)" }
        scrolledUpRows[bodyHeight - 1] = "            ↓ 24 lines"
        host.ingestLive(Self.makeGrid(screen: .alternate, columns: 48, rows: scrolledUpRows + footer, tracksMouse: true))
        #expect(!host.isAtLiveBottomWithNothingBelowForPan())
    }

    @MainActor
    @Test("Upward alternate-screen scroll prefetches multi-line batches early without double-stacking before grid arrives")
    func alternateScreenUpwardPrefetchBatchesDeeplyAndWaitsForGridBeforeNextBatch() {
        let viewportRows = 38
        let footer = ["────────────", "> prompt"]
        let bodyHeight = viewportRows - footer.count // 36 rows
        let transcript = (0..<160).map { "deep-row-\(String(format: "%03d", $0)) content" }

        func frame(scrollUp: Int) -> CmuxGrid {
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            return Self.makeGrid(
                screen: .alternate,
                columns: 48,
                rows: Array(transcript[top..<bottom]) + footer,
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        host.ingest(frame(scrollUp: 0))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: -16)
        host.scrollViewDidScroll(host.scrollView)

        // 36-row body => 55% = 19 rows => 6 wheel lines in ONE batch (not 1!).
        #expect(requests.count == 1)
        #expect(requests.first?.older == true)
        #expect((requests.first?.lines ?? 0) >= 5)

        // Scrolling again immediately before the first grid returns must NOT double-stack a 2nd batch.
        host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host.scrollViewDidScroll(host.scrollView)
        #expect(requests.count == 1)

        // Mac returns 18 older rows: offset shifts by +18*16 = +288 -> +264 pt,
        // and because 264 pt is still inside the 1.5x viewport prefetch runway,
        // the next multi-line batch fires immediately with 0 ms cooldown!
        host.ingest(frame(scrollUp: 18))
        #expect(abs(host.scrollView.contentOffset.y - 264) < 0.01)
        #expect(requests.count == 2)
        #expect(requests.last?.older == true)
        #expect((requests.last?.lines ?? 0) >= 5)
    }

    @MainActor
    @Test("Backgrounding resets history scroll state so reopening never oscillates remote scroll on live frames")
    func backgroundingResetsScrollStateAndHiddenOverlayNeverSendsSpontaneousScroll() {
        let viewportRows = 24
        let footer = ["────────────", "> prompt"]
        let bodyHeight = viewportRows - footer.count
        let transcript = (0..<120).map { "resume-row-\(String(format: "%03d", $0)) content" }

        func frame(scrollUp: Int) -> CmuxGrid {
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            var body = Array(transcript[top..<bottom])
            if scrollUp > 0 {
                body[body.count - 1] = "            ↓ \(scrollUp) lines"
            }
            return Self.makeGrid(
                screen: .alternate,
                columns: 48,
                rows: body + footer,
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        // Simulate user scrolled up before backgrounding the app.
        host.ingest(frame(scrollUp: 0))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.ingest(frame(scrollUp: 10))
        host.ingest(frame(scrollUp: 20))
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)
        #expect(host.store.distanceFromLiveBottom == 20)

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        // App backgrounds -> resets stale scroll state.
        host.didEnterBackground()
        #expect(host.isHidden)
        #expect(host.store.isEmpty)

        // App reopens while agy is streaming shifted frames (e.g. ↓ 20 lines -> ↓ 11 lines -> ↓ 47 lines):
        // without user touch, ZERO spontaneous remote scroll commands may fire!
        host.ingestLive(frame(scrollUp: 20))
        host.ingestLive(frame(scrollUp: 11))
        host.ingestLive(frame(scrollUp: 47))
        #expect(requests.isEmpty)
        #expect(host.isHidden)
    }

    @MainActor
    @Test("Scroll indicator hides in dynamically growing alternate mode, stays steady in primary mode, and never re-invokes onWillShowOverlay per scroll frame")
    func scrollIndicatorVisibilityAndOverlayHookAvoidPerFrameFlicker() {
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 384))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: 24,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        var showOverlayCalls = 0
        host.onWillShowOverlay = {
            showOverlayCalls += 1
        }

        // Primary mode (known upfront scrollback) shows the vertical scroll indicator.
        let primaryRows = (0..<24).map { "live-\($0)" }
        let primaryScrollback = (0..<120).map { "hist-\($0)" }
        host.ingest(Self.makeGrid(screen: .primary, columns: 48, rows: primaryRows, scrollback: primaryScrollback))
        #expect(host.scrollView.showsVerticalScrollIndicator)

        // Dragging shows the overlay once; subsequent scroll frames must NOT re-trigger showOverlay.
        host.scrollViewWillBeginDragging(host.scrollView)
        #expect(showOverlayCalls == 1)
        for step in 1...10 {
            host.scrollView.contentOffset = CGPoint(x: 0, y: max(0, host.maxOffsetY - CGFloat(step * 16)))
            host.scrollViewDidScroll(host.scrollView)
        }
        #expect(showOverlayCalls == 1)
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)

        // Switching to alternate mode (unknown top depth growing via upward prefetch) hides
        // the native vertical indicator so top-prepends never sawtooth-flicker the thumb.
        let altRows = (0..<24).map { "alt-\($0)" }
        host.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: altRows, tracksMouse: true))
        #expect(!host.scrollView.showsVerticalScrollIndicator)
    }

    @Test("Claude Code trailing-arrow Jump to bottom badge never leaks into bodyRows or duplicates lines on return")
    func claudeCodeJumpToBottomBadgeNeverStampsOrDuplicatesRows() {
        #expect(TerminalRowStore.isTransientScrollIndicator("          Jump to bottom (click) ↓"))
        #expect(TerminalRowStore.downwardScrollIndicatorLines("          Jump to bottom (click) ↓") == 1)
        #expect(TerminalRowStore.isTransientScrollIndicator("Scroll to bottom ↓"))
        #expect(TerminalRowStore.downwardScrollIndicatorLines("Scroll to bottom ↓") == 1)
        #expect(!TerminalRowStore.isTransientScrollIndicator("Normal text mentioning ↓ without badge"))

        let transcript: [String] = [
            "Today's 11:30 run finished at 11:35 with all ok",
            "the mini and the sync log, not just my notes.",
            "",
            "Between those runs nothing is re-pulled.",
            "13:00 is not seen until 05:00 the next morning.",
            "",
            "One thing I noticed: 130 commits behind main",
            "yet, and I will before changing anything.",
            "",
            "What do you want to change about route transfers",
            "something in the builder itself?",
            "",
            "* Cooked for 14s · done 8:04 PM",
            "",
            "* recap: We're starting work on route transfers;",
            "  at 05:30 and 08:00. Next, tell me what changed",
            "  refreshes or something in the builder.",
            "",
        ]
        let footer = [
            String(repeating: "─", count: 48),
            "> add an afternoon sync run",
            String(repeating: "─", count: 48),
            ">> auto mode on (shift+tab to cycle)",
        ]
        let bodyHeight = 12
        let cols = 56
        func makeFrame(top: Int, showBadge: Bool) -> CmuxGrid {
            var visible = Array(transcript[top..<(top + bodyHeight)])
            if showBadge {
                visible[bodyHeight - 2] = "             Jump to bottom (click) ↓"
            }
            return Self.makeGrid(screen: .alternate, columns: cols, rows: visible + footer, tracksMouse: true)
        }

        var store = TerminalRowStore()
        // Start at live bottom (top = 6), padded into a taller 28-row phone viewport.
        _ = store.ingest(makeFrame(top: 6, showBadge: false), localColumns: cols, localRows: 28)
        // Scroll up to top = 0 with Claude Code's `Jump to bottom (click) ↓` badge.
        _ = store.ingest(makeFrame(top: 3, showBadge: true), localColumns: cols, localRows: 28, preserveHistoryOnUnmatched: true)
        #expect(store.remoteScrollBackLines == 1)
        _ = store.ingest(makeFrame(top: 0, showBadge: true), localColumns: cols, localRows: 28, preserveHistoryOnUnmatched: true)
        #expect(!store.bodyRows.contains { $0.plainText.contains("Jump to bottom") })

        // Scroll back down to bottom (badge disappears).
        _ = store.ingest(makeFrame(top: 3, showBadge: true), localColumns: cols, localRows: 28, preserveHistoryOnUnmatched: true)
        _ = store.ingest(makeFrame(top: 6, showBadge: false), localColumns: cols, localRows: 28, preserveHistoryOnUnmatched: false)
        #expect(store.remoteScrollBackLines == nil)

        let texts = store.bodyRows.map(\.plainText)
        #expect(!texts.contains { $0.contains("Jump to bottom") })
        #expect(texts.filter { $0.contains("something in the builder itself?") }.count == 1)
        #expect(texts.filter { $0.contains("Cooked for 14s") }.count == 1)
        #expect(texts.filter { $0.contains("at 05:30 and 08:00") }.count == 1)
    }

    @MainActor
    @Test("Downward sync stall at phone bottom snaps stale tail rows and hides overlay cleanly")
    func downwardSyncStallAtPhoneBottomSnapsAndHidesOverlay() async throws {
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 384))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: 16,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        let footer = [
            String(repeating: "─", count: 40),
            "> prompt",
            String(repeating: "─", count: 40),
            ">> status",
        ]
        let lines = (0..<24).map { "line-\($0)-unique-content" }
        func frame(top: Int) -> CmuxGrid {
            Self.makeGrid(screen: .alternate, columns: 48, rows: Array(lines[top..<(top + 12)]) + footer, tracksMouse: true)
        }

        host.ingest(frame(top: 12))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.ingest(frame(top: 6))
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)
        #expect(!host.isHidden)
        #expect(host.store.distanceFromLiveBottom == 6)

        // Simulate the remote already stopping at bottom while `store` still has stale rows below.
        host.scrollView.contentOffset = CGPoint(x: 0, y: host.maxOffsetY)
        host.onRequestRemoteScroll = { _, _ in }
        for _ in 0..<5 {
            host.syncRemoteScrollIfNeeded()
            if host.isHidden { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(host.store.distanceFromLiveBottom == 0)
        #expect(host.isHidden)
    }

    private static let shortDock = [
        String(repeating: "─", count: 40),
        "> prompt",
        String(repeating: "─", count: 40),
        ">> status",
    ]

    private static func alternateFrame(_ body: [String], dock: [String] = shortDock) -> CmuxGrid {
        makeGrid(screen: .alternate, columns: 48, rows: body + dock, tracksMouse: true)
    }

    private static func makeScrollView(rows: Int) -> TerminalHistoryScrollView {
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(rows) * 16))
        host.updateMetrics(
            gridOrigin: .zero, cellSize: CGSize(width: 8, height: 16),
            columns: 48, rows: rows, fontSize: 13, fontFamily: nil, theme: .default)
        return host
    }

    @Test("A bottom dock that grows and shrinks leaves the store at the live bottom")
    func dockResizeAtLiveBottomLeavesNoRowsBelowTheWindow() {
        let lines = (0..<24).map { "line-\($0)-unique-content" }
        let tallDock = Self.shortDock.prefix(2) + ["  second line", "  third line", "  fourth line"]
            + Self.shortDock.suffix(2)
        var store = TerminalRowStore()
        func ingest(_ body: Range<Int>, dock: [String]) {
            _ = store.ingest(
                Self.alternateFrame(Array(lines[body]), dock: dock), localColumns: 48, localRows: 16)
        }
        ingest(6..<18, dock: Self.shortDock)
        ingest(8..<20, dock: Self.shortDock)
        #expect(store.distanceFromLiveBottom == 0)
        ingest(11..<20, dock: Array(tallDock))
        #expect(store.distanceFromLiveBottom == 0)
        ingest(8..<20, dock: Self.shortDock)
        #expect(store.distanceFromLiveBottom == 0)

        // The same downward move without a dock change is a scroll into history.
        ingest(10..<22, dock: Self.shortDock)
        ingest(6..<18, dock: Self.shortDock)
        #expect(store.distanceFromLiveBottom == 4)
        let canvas = store.bodyRows.map(\.plainText)
        #expect(canvas == Array(lines[6..<22]))
    }

    @Test("Padding above a shorter server grid never becomes scrollback")
    func topPaddingNeverBecomesScrollback() {
        let lines = (0..<30).map { "line-\($0)-unique-content" }
        var store = TerminalRowStore()
        func blankRowsAfterIngest(_ body: Range<Int>, localRows: Int) -> Int {
            _ = store.ingest(Self.alternateFrame(Array(lines[body])), localColumns: 48, localRows: localRows)
            return store.bodyRows.filter(\.plainText.isEmpty).count
        }
        // The phone grows to 22 rows while cmux still streams 16, then cmux catches up.
        let matching = blankRowsAfterIngest(8..<20, localRows: 16)
        let padded = blankRowsAfterIngest(8..<20, localRows: 22)
        let streamed = blankRowsAfterIngest(10..<22, localRows: 22)
        let caughtUp = blankRowsAfterIngest(4..<22, localRows: 22)
        let blankRows: [Int] = [matching, padded, streamed, caughtUp]
        // The two lines that streamed out take the place of two padding rows.
        #expect(blankRows == [0, 6, 4, 0])
        #expect(store.distanceFromLiveBottom == 0)
    }

    @Test("A server grid one row shorter for a moment keeps the history being read", arguments: [0, 1])
    func oneRowServerNudgeKeepsAlignedHistory(headerRows: Int) {
        let lines = (0..<40).map { "line-\($0)-unique-content" }
        let header = Array(repeating: "> sticky turn header", count: headerRows)
        var store = TerminalRowStore()
        func ingest(_ body: Range<Int>) -> TerminalRowStoreUpdate {
            store.ingest(
                Self.alternateFrame(header + lines[body]), localColumns: 48, localRows: 22 + headerRows)
        }
        func transcript() -> [String] {
            store.bodyRows.map(\.plainText).filter { $0.hasPrefix("line-") }
        }
        for body in [8..<26, 10..<28, 12..<30, 14..<32] { _ = ingest(body) }
        // At the live bottom the nudge is no scroll.
        for body in [15..<32, 14..<32] {
            let nudged = ingest(body)
            #expect(!nudged.reset)
            #expect(store.distanceFromLiveBottom == 0)
            #expect(transcript() == Array(lines[8..<32]))
        }
        // Four rows up it leaves the way back, whichever end the program gives the row up at.
        for shorter in [11..<28, 10..<27] {
            _ = ingest(10..<28)
            #expect(store.distanceFromLiveBottom == 4)
            let nudged = ingest(shorter)
            #expect(!nudged.reset)
            #expect(store.distanceFromLiveBottom >= 4)
            _ = ingest(10..<28)
            #expect(store.distanceFromLiveBottom == 4)
            #expect(transcript() == Array(lines[8..<32]))
        }
        _ = ingest(14..<32)
        #expect(store.distanceFromLiveBottom == 0)
        #expect(transcript() == Array(lines[8..<32]))
        // A grid that stays shorter streams on without losing a line under its padding.
        for body in [16..<32, 19..<35, 21..<37, 19..<37] { _ = ingest(body) }
        #expect(store.distanceFromLiveBottom == 0)
        #expect(transcript() == Array(lines[8..<37]))
    }

    @Test("A sticky header under padding is pinned on the first scroll")
    func stickyHeaderUnderPaddingNeverEntersTheTranscript() {
        let lines = (0..<40).map { "line-\($0)-unique-content" }
        var store = TerminalRowStore()
        for body in [10..<24, 13..<27, 15..<29] {
            _ = store.ingest(
                Self.alternateFrame(["> sticky turn header"] + lines[body]), localColumns: 48, localRows: 22)
        }
        #expect(store.bodyRows.map(\.plainText) == Array(lines[10..<29]))
    }

    @Test("Rows a program keeps blank erase nothing when the server grid is one row shorter for a moment")
    func oneRowServerNudgeKeepsLinesUnderBlankRows() {
        let lines = (0..<40).map { "line-\($0)-unique-content" }
        for shorter in [10..<27, 11..<28] {
            var store = TerminalRowStore()
            func ingest(_ body: Range<Int>) {
                let update = store.ingest(
                    Self.alternateFrame([""] + lines[body] + [""]), localColumns: 48, localRows: 24)
                #expect(update.reset == (body.lowerBound == 8))
            }
            for steps in [[8..<26, 10..<28, 12..<30, 14..<32, 10..<28, shorter], [10..<28, 14..<32]] {
                steps.forEach(ingest)
                let transcript = store.bodyRows.map(\.plainText).filter { $0.hasPrefix("line-") }
                #expect(transcript == Array(lines[8..<32]))
            }
            #expect(store.distanceFromLiveBottom == 0)
        }
    }

    @Test("Short content that moves with the padding at the live bottom is no scroll")
    func paddingMovingShortContentStaysAtLiveBottom() {
        let lines = (0..<4).map { "line-\($0)-unique-content" }
        var store = TerminalRowStore()
        for gap in [14, 8, 14, 13, 14] {
            _ = store.ingest(
                Self.alternateFrame(lines + Array(repeating: "", count: gap)), localColumns: 48, localRows: 22)
            #expect(store.distanceFromLiveBottom == 0)
            let transcript = store.bodyRows.map(\.plainText).filter { $0.hasPrefix("line-") }
            #expect(transcript == lines)
        }
        #expect(store.bodyRows.count == store.visibleBodyRowCount)
    }

    @Test("A screen row that stays blank never erases the transcript scrolling under it")
    func blankScreenRowsKeepCapturedLines() {
        let lines = (0..<40).map { "line-\($0)-unique-content" }
        var store = TerminalRowStore()
        // The program keeps its first row and the row above its dock blank.
        func transcriptAfterIngest(_ body: Range<Int>) -> [String] {
            _ = store.ingest(Self.alternateFrame([""] + lines[body] + [""]))
            return store.bodyRows.map(\.plainText).filter { $0.hasPrefix("line-") }
        }
        _ = transcriptAfterIngest(18..<28)
        let streamed = transcriptAfterIngest(20..<30)
        #expect(streamed == Array(lines[18..<30]))
        let scrolledUp = transcriptAfterIngest(17..<27)
        #expect(scrolledUp == Array(lines[17..<30]))
        let returned = transcriptAfterIngest(20..<30)
        #expect(returned == Array(lines[17..<30]))
        #expect(store.distanceFromLiveBottom == 0)
    }

    @MainActor
    @Test("Drift from a server grid still at another height snaps without wheeling the Mac")
    func gridMismatchDriftSnapsWithoutRemoteWheel() {
        let lines = (0..<24).map { "line-\($0)-unique-content" }
        let host = Self.makeScrollView(rows: 20)
        host.isDirectMode = true
        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { requests.append(($0, $1)) }

        host.ingestLive(Self.alternateFrame(Array(lines[6..<18])))
        host.ingestLive(Self.alternateFrame(Array(lines[3..<15])))
        host.scrollView.contentOffset = CGPoint(x: 0, y: host.maxOffsetY)
        host.syncRemoteScrollIfNeeded()
        #expect(requests.isEmpty)
        #expect(host.store.distanceFromLiveBottom == 0)
    }

    @MainActor
    @Test("A one-row server nudge while reading history still wheels the Mac back down")
    func oneRowServerNudgeKeepsTheReturnWheel() async throws {
        let lines = (0..<40).map { "line-\($0)-unique-content" }
        let host = Self.makeScrollView(rows: 22)
        host.isDirectMode = true
        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { requests.append(($0, $1)) }
        func ingest(_ body: Range<Int>) { host.ingestLive(Self.alternateFrame(Array(lines[body]))) }
        [8..<26, 10..<28, 12..<30, 14..<32].forEach(ingest)
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = .zero
        host.scrollViewDidScroll(host.scrollView)
        #expect(requests.first?.older == true)
        [10..<28, 11..<28, 10..<28].forEach(ingest)
        #expect(host.store.distanceFromLiveBottom == 4)
        requests = []
        host.scrollToLiveBottom()
        let wheelCooldownDeadline = ContinuousClock.now + .seconds(5)
        while requests.isEmpty, ContinuousClock.now < wheelCooldownDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(requests.first?.older == false)
    }

    @MainActor
    @Test("Purging drops the pooled tile views, not only the visible ones")
    func purgeReleasesPooledTiles() {
        func imageViews(in view: UIView) -> Int {
            view.subviews.reduce(view is UIImageView ? 1 : 0) { $0 + imageViews(in: $1) }
        }
        let host = Self.makeScrollView(rows: 37)
        let untouched = imageViews(in: host)
        host.ingest(Self.makeGrid(
            rows: (0..<37).map { "live line \($0)" }, scrollback: (0..<400).map { "scrollback line \($0)" },
            historyRows: 400))
        host.scrollViewWillBeginDragging(host.scrollView)
        for y in stride(from: host.maxOffsetY, through: 0, by: -400) {
            host.scrollView.contentOffset = CGPoint(x: 0, y: y)
            host.scrollViewDidScroll(host.scrollView)
        }
        #expect(imageViews(in: host) > untouched)
        host.purgeTiles()
        #expect(imageViews(in: host) == untouched)
    }

    @Test("bottomInputDock finds Claude Code prompt even when remote grid is much shorter than local viewport")
    func bottomInputDockFindsPromptInPaddedShortRemoteGrid() {
        var rows = (0..<18).map { "transcript line \($0)" }
        rows.append(String(repeating: "─", count: 40))
        rows.append("> add an afternoon sync run")
        rows.append(String(repeating: "─", count: 40))
        rows.append(">> auto mode on (shift+tab to cycle)")
        // Pad to a 64-row phone viewport (simulating a 22-row remote pane on a 64-row phone).
        rows.append(contentsOf: Array(repeating: "", count: 64 - rows.count))
        let dock = TerminalRowStore.bottomInputDock(in: rows)
        #expect(dock?.ruleRow == 18)
        #expect(dock?.rowCount == 64 - 18)
    }

    @MainActor
    @Test("First upward flick on an alternate-screen pane stays visible until the Mac replies and reveals older rows")
    func firstUpwardFlickSurvivesRubberBandReleaseUntilMacResponds() {
        let viewportRows = 26
        let footer = [
            String(repeating: "─", count: 43),
            ">",
            String(repeating: "─", count: 31) + " ctx 98% ──",
            "? for shortcuts",
            "status | Day 0h",
        ]
        let bodyHeight = viewportRows - footer.count // 21 rows
        let transcript = (0..<80).map { "agy-row-\(String(format: "%03d", $0)) output" }

        func frame(scrollUp: Int) -> CmuxGrid {
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            return Self.makeGrid(
                screen: .alternate,
                columns: 43,
                rows: Array(transcript[top..<bottom]) + footer,
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 43,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        host.ingestLive(frame(scrollUp: 0))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host.scrollViewDidScroll(host.scrollView)
        #expect(requests.count == 1)
        #expect(requests[0].older == true)
        // Dock-aware 21-row body => 55% = 11.5 rows => 3 wheel lines on first batch.
        #expect(requests[0].lines == 3)

        // Finger lifts and UIKit rubber-band returns to y = 0 BEFORE the Mac replies.
        host.scrollView.contentOffset = .zero
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)
        // Overlay must stay active while awaiting the upward response instead of hiding and dropping it.
        #expect(!host.isHidden)

        // Mac replies with 9 older rows via `ingestLive`: rows stitch and reveal at y = 0.
        host.ingestLive(frame(scrollUp: 9))
        #expect(!host.isHidden)
        #expect(host.store.distanceFromLiveBottom == 9)
        #expect(host.store.bodyRows.first?.plainText == transcript[transcript.count - bodyHeight - 9])
        #expect(abs(host.scrollView.contentOffset.y) < 0.01)

        // Typing (`scrollToLiveBottom`) while awaiting an upward reply cancels waiting and hides cleanly.
        let host2 = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host2.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 43,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)
        host2.onRequestRemoteScroll = { _, _ in }
        host2.ingestLive(frame(scrollUp: 0))
        host2.scrollViewWillBeginDragging(host2.scrollView)
        host2.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host2.scrollViewDidScroll(host2.scrollView)
        host2.scrollView.contentOffset = .zero
        host2.scrollViewDidEndDragging(host2.scrollView, willDecelerate: false)
        #expect(!host2.isHidden)
        host2.scrollToLiveBottom(animated: false)
        #expect(host2.isHidden)
    }

    @MainActor
    @Test("Upward prefetch halves batch size on overshoot and adapts to observed rows per wheel line")
    func upwardPrefetchAdaptsOnOvershoot() throws {
        let viewportRows = 26
        let footer = [
            String(repeating: "─", count: 43),
            ">",
            String(repeating: "─", count: 43),
            "? for shortcuts",
            "status",
        ]
        let bodyHeight = viewportRows - footer.count // 21 rows
        let transcript = (0..<120).map { "accel-row-\(String(format: "%03d", $0)) content" }

        func frame(scrollUp: Int) -> CmuxGrid {
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            return Self.makeGrid(
                screen: .alternate,
                columns: 43,
                rows: Array(transcript[top..<bottom]) + footer,
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 43,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        host.ingest(frame(scrollUp: 0))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host.scrollViewDidScroll(host.scrollView)
        let firstBatch = try #require(requests.first?.lines)
        #expect(firstBatch == 3)

        // Simulate an accelerating TUI jumping 40 rows (zero overlap with the 21-row body).
        host.ingest(frame(scrollUp: 40))
        try #require(requests.count == 2)
        #expect(requests[1].older == true)
        #expect(requests[1].lines == 1)

        // Next smaller batch returns 9 rows (9 rows/line measured).
        // Start a brand-new drag (which clears `upwardBatchCap`) and prove `observedUpwardRowsPerLine`
        // alone keeps the batch size capped at 1 line.
        host.ingest(frame(scrollUp: 49))
        #expect(host.store.distanceFromLiveBottom == 9)
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host.scrollViewDidScroll(host.scrollView)
        try #require(requests.count >= 3)
        #expect(requests.last?.lines == 1)
    }

    @MainActor
    @Test("Repeated unmatched upward overshoots with preserved history stop instead of looping")
    func upwardOvershootWithPreservedHistoryTripsRemoteTopInsteadOfLooping() {
        let viewportRows = 26
        let footer = [
            String(repeating: "─", count: 43),
            ">",
            String(repeating: "─", count: 43),
            "? for shortcuts",
            "status",
        ]
        let bodyHeight = viewportRows - footer.count
        let transcript = (0..<180).map { "loop-row-\(String(format: "%03d", $0)) content" }

        func frame(scrollUp: Int) -> CmuxGrid {
            let bottom = transcript.count - scrollUp
            let top = max(0, bottom - bodyHeight)
            return Self.makeGrid(
                screen: .alternate,
                columns: 43,
                rows: Array(transcript[top..<bottom]) + footer,
                tracksMouse: true)
        }

        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 43,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        host.ingest(frame(scrollUp: 0))
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host.scrollViewDidScroll(host.scrollView)
        #expect(requests.count == 1)

        // First prefetch succeeds so `isViewingHistory` / `preserveHistoryOnUnmatched` is active.
        host.ingest(frame(scrollUp: 9))
        #expect(host.store.distanceFromLiveBottom == 9)

        // Repeated zero-overlap overshoots while dragging must trip `reachedRemoteTop` and stop.
        for jump in [60, 100, 140, 155] {
            host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
            host.scrollViewDidScroll(host.scrollView)
            host.ingest(frame(scrollUp: jump))
        }
        let countAfterLock = requests.count
        host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host.scrollViewDidScroll(host.scrollView)
        #expect(requests.count == countAfterLock)
    }

    @MainActor
    @Test("Stalled upward scroll hides after timeout on empty top and unlocks on the next drag")
    func upwardTopLockResetsOnNewDragAndEmptyFlickHidesAfterTimeout() async throws {
        let viewportRows = 20
        let footer = ["────────────", "> prompt"]
        let bodyHeight = viewportRows - footer.count
        let liveRows = (0..<bodyHeight).map { "only-page-\($0)" } + footer
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        host.ingestLive(Self.makeGrid(screen: .alternate, columns: 48, rows: liveRows, tracksMouse: true))

        // 1. Flick up and release when the pane has no scrollback: overlay stays visible while waiting,
        //    then cleanly hides once the upward response timeout elapses with no reply.
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host.scrollViewDidScroll(host.scrollView)
        host.scrollView.contentOffset = .zero
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)
        #expect(!host.isHidden)
        #expect(requests.count == 1)

        let hideDeadline = ContinuousClock.now + .seconds(2)
        while !host.isHidden, ContinuousClock.now < hideDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(host.isHidden)

        // 2. Hold pull past top until all 3 stalled upward attempts trip `reachedRemoteTop` at maxOffsetY == 0.
        requests.removeAll()
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host.scrollViewDidScroll(host.scrollView)

        let stallDeadline = ContinuousClock.now + .seconds(3)
        while requests.count < 3, ContinuousClock.now < stallDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(requests.count == 3)
        // Wait past the 3rd attempt's timeout so `reachedRemoteTop` trips and stops further retries.
        try await Task.sleep(for: .milliseconds(550))
        let countAfterTopLock = requests.count
        #expect(countAfterTopLock == 3)
        // 3. Starting a brand-new drag directly from the locked state must clear `reachedRemoteTop`.
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: -24)
        host.scrollViewDidScroll(host.scrollView)
        #expect(requests.count == countAfterTopLock + 1)
        #expect(requests.last?.older == true)
    }

    @MainActor
    @Test("Primary-screen hidden ingest preserves deep initial backfill and streaming history past 240 rows")
    func primaryScreenHiddenIngestPreservesDeepBackfillAndStreamingHistory() {
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 480))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 60,
            rows: 30,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        // Frame 1: real cmux initial viewport (0 scrollback rows sent, but historyRows already == 2000).
        let live0 = (0..<30).map { "live-init-\($0)" }
        host.ingestLive(Self.makeGrid(screen: .primary, rows: live0, scrollback: [], historyRows: 2000))
        #expect(host.isHidden)

        // Frame 2: deep 2,000-row initial backfill while overlay stays hidden.
        let deepSB = (0..<2000).map { "backfill-\($0)" }
        host.ingestLive(Self.makeGrid(screen: .primary, rows: live0, scrollback: deepSB, historyRows: 2000))
        #expect(host.isHidden)

        // Frame 3: subsequent live poll drops to the 240-row window while user hasn't scrolled yet.
        let livePollSB = (1760..<2000).map { "backfill-\($0)" }
        host.ingestLive(Self.makeGrid(screen: .primary, rows: live0, scrollback: livePollSB, historyRows: 2000))

        // 300 more lines stream into scrollback in two 150-line jumps (still hidden at bottom).
        let stream1SB = (1910..<2150).map { $0 < 2000 ? "backfill-\($0)" : "stream-\($0 - 2000)" }
        host.ingestLive(Self.makeGrid(screen: .primary, rows: live0, scrollback: stream1SB, historyRows: 2150))
        let stream2SB = (2060..<2300).map { "stream-\($0 - 2000)" }
        host.ingestLive(Self.makeGrid(screen: .primary, rows: live0, scrollback: stream2SB, historyRows: 2300))

        // User starts dragging up: all 2,300 history rows + 30 live rows must be preserved and scrollable.
        host.scrollViewWillBeginDragging(host.scrollView)
        #expect(host.store.bodyRows.count == 2330)
        #expect(host.store.bodyRows.first?.plainText == "backfill-0")
        #expect(host.store.bodyRows[2299].plainText == "stream-299")
        #expect(host.maxOffsetY >= CGFloat(2299) * 16)
    }

    @MainActor
    @Test("Direct-mode ingestLive ingests first and sparse frames immediately and coalesces rapid bursts")
    func directModeIngestLiveCoalescesBurstsAndKeepsFirstFrameImmediate() async throws {
        var now: CFTimeInterval = 100.0
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 384))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: 24,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)
        host.directModeNow = { now }
        host.isDirectMode = true

        host.ingestLive(Self.makeGrid(screen: .primary, rows: ["frame-0"], scrollback: [], historyRows: 0))
        #expect(host.store.bodyRows.first?.plainText == "frame-0")
        let initialTiles = host.activeTileCountForTesting
        #expect(initialTiles > 0)

        now += 0.010
        host.ingestLive(Self.makeGrid(screen: .primary, rows: ["frame-1"], scrollback: [], historyRows: 0))
        #expect(host.activeTileCountForTesting == initialTiles)
        now += 0.010
        host.ingestLive(Self.makeGrid(screen: .primary, rows: ["frame-2"], scrollback: [], historyRows: 0))
        #expect(host.store.bodyRows.first?.plainText == "frame-0")
        #expect(host.activeTileCountForTesting == initialTiles)

        now += 0.040
        let deadline = ContinuousClock.now + .seconds(2)
        while host.store.bodyRows.first?.plainText != "frame-2", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(host.store.bodyRows.first?.plainText == "frame-2")

        now += 0.050
        host.ingestLive(Self.makeGrid(screen: .primary, rows: ["frame-3"], scrollback: [], historyRows: 0))
        #expect(host.store.bodyRows.first?.plainText == "frame-3")
    }

    @MainActor
    @Test("Direct-mode overdue timer preserves bridging primary-screen history checkpoint")
    func directModeOverdueTimerPreservesPrimaryHistoryBridge() {
        var now: CFTimeInterval = 100.0
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 480))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 60,
            rows: 30,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)
        host.directModeNow = { now }
        host.isDirectMode = true

        let live = (0..<30).map { "live-\($0)" }
        let sb0 = (0..<2000).map { "line-\($0)" }
        let sb1 = (1910..<2150).map { "line-\($0)" }
        let sb2 = (2060..<2300).map { "line-\($0)" }

        host.ingestLive(Self.makeGrid(screen: .primary, rows: live, scrollback: sb0, historyRows: 2000))
        now += 0.020
        host.ingestLive(Self.makeGrid(screen: .primary, rows: live, scrollback: sb1, historyRows: 2150))
        now += 0.020
        host.ingestLive(Self.makeGrid(screen: .primary, rows: live, scrollback: sb2, historyRows: 2300))

        host.scrollViewWillBeginDragging(host.scrollView)
        #expect(host.store.bodyRows.count == 2330)
        #expect(host.store.bodyRows.first?.plainText == "line-0")
        #expect(host.store.bodyRows[2299].plainText == "line-2299")
    }

    @MainActor
    @Test("Direct-mode alternate-screen burst preserves intermediate stitching frames at default interval")
    func directModeAlternateBurstPreservesRowStitching() {
        var now: CFTimeInterval = 100.0
        let lines = (0..<24).map { "line-\($0)-unique-content" }
        let host = Self.makeScrollView(rows: 16)
        host.directModeNow = { now }
        host.isDirectMode = true

        host.ingestLive(Self.alternateFrame(Array(lines[0..<12])))
        let initialTiles = host.activeTileCountForTesting
        #expect(initialTiles > 0)
        now += 0.012
        host.ingestLive(Self.alternateFrame(Array(lines[6..<18])))
        #expect(host.activeTileCountForTesting >= initialTiles)
        now += 0.012
        host.ingestLive(Self.alternateFrame(Array(lines[12..<24])))
        #expect(host.activeTileCountForTesting >= initialTiles)

        host.scrollViewWillBeginDragging(host.scrollView)
        let stitched = host.store.bodyRows.map(\.plainText)
        #expect(stitched == lines)
    }

    @Test("Primary-screen delta == 0 computes minimal dirtyRowRange and stays nil on no-op")
    func primaryDeltaZeroDirtyRowRangeIsMinimal() {
        var store = TerminalRowStore()
        let scrollback = (0..<10).map { "hist-\($0)" }
        let live0 = (0..<20).map { "live-\($0)" }
        _ = store.ingest(Self.makeGrid(screen: .primary, rows: live0, scrollback: scrollback, historyRows: 10))
        #expect(store.bodyRows.count == 30)

        // Identical frame: zero dirty rows.
        let noop = store.ingest(Self.makeGrid(screen: .primary, rows: live0, scrollback: scrollback, historyRows: 10))
        #expect(noop.dirtyRowRange == nil)

        // Single-row spinner tick on live row 19 (body row 29).
        var live1 = live0
        live1[19] = "spinner-tick-1"
        let single = store.ingest(Self.makeGrid(screen: .primary, rows: live1, scrollback: scrollback, historyRows: 10))
        #expect(single.dirtyRowRange == 29..<30)

        // Two changed rows (live rows 2 and 7 -> body rows 12..<18).
        var live2 = live1
        live2[2] = "updated-2"
        live2[7] = "updated-7"
        let span = store.ingest(Self.makeGrid(screen: .primary, rows: live2, scrollback: scrollback, historyRows: 10))
        #expect(span.dirtyRowRange == 12..<18)
    }

    @Test("Row builder skips sorting when rowSpansSorted is true and sorts unsorted spans identically")
    func buildRowsRespectsRowSpansSortedAndSortsUnsortedSpans() throws {
        let json = """
        {
          "format": "cmux.render-grid.v1",
          "surface_id": "s1",
          "render_epoch": "e1",
          "columns": 20,
          "rows": 2,
          "full": true,
          "active_screen": "primary",
          "anchor": "screen",
          "styles": [{"id": 1, "bold": true}],
          "row_spans": [
            {"row": 0, "column": 0, "text": "hello", "style_id": 1},
            {"row": 0, "column": 6, "text": "world", "style_id": 0},
            {"row": 1, "column": 2, "text": "abc", "style_id": 0},
            {"row": 1, "column": 8, "text": "xyz", "style_id": 1}
          ]
        }
        """
        let sortedGrid = try CmuxGrid.decodeWire(from: Data(json.utf8), previous: nil)
        #expect(sortedGrid.scrollbackProvenance.rowSpansSorted)

        var unsortedGrid = sortedGrid
        unsortedGrid.rowSpans = sortedGrid.rowSpans.reversed()
        #expect(!unsortedGrid.scrollbackProvenance.rowSpansSorted)

        var sortedStore = TerminalRowStore()
        _ = sortedStore.ingest(sortedGrid)
        var unsortedStore = TerminalRowStore()
        _ = unsortedStore.ingest(unsortedGrid)

        #expect(sortedStore.bodyRows == unsortedStore.bodyRows)
        #expect(sortedStore.bodyRows[0].plainText == "hello world")
        #expect(sortedStore.bodyRows[1].plainText == "  abc   xyz")
    }

    @Test("Primary incremental fast path uses O(1) hydratedScrollbackRows with carried openingHistory")
    func primaryIncrementalFastPathPreservesCarriedOpeningHistory() throws {
        func wireJSON(
            maxScrollback: Int,
            scrollbackRange: Range<Int>,
            historyRows: Int,
            live0: String
        ) -> Data {
            let sbSpans = scrollbackRange.enumerated().map { idx, lineNum in
                #"{"row":\#(idx),"column":0,"text":"hist-\#(lineNum)","style_id":0}"#
            }.joined(separator: ",")
            let json = """
            {
              "format": "cmux.render-grid.v1",
              "surface_id": "s1",
              "render_epoch": "e1",
              "columns": 20,
              "rows": 2,
              "full": true,
              "active_screen": "primary",
              "anchor": "screen",
              "max_scrollback_rows": \(maxScrollback),
              "scrollback_rows": \(scrollbackRange.count),
              "history_rows": \(historyRows),
              "row_space_revision": 1,
              "scrollback_spans": [\(sbSpans)],
              "row_spans": [
                {"row": 0, "column": 0, "text": "\(live0)", "style_id": 0},
                {"row": 1, "column": 0, "text": "live-1", "style_id": 0}
              ]
            }
            """
            return Data(json.utf8)
        }

        // Frame 0 (viewport-only opening), Frame 1 (deep backfill of 100 rows -> sets openingHistory),
        // Frame 2 (smaller live window of 10 rows -> carries openingHistory).
        let f0 = try CmuxGrid.decodeWire(from: wireJSON(maxScrollback: 0, scrollbackRange: 0..<0, historyRows: 100, live0: "live-0"), previous: nil)
        let f1 = try CmuxGrid.decodeWire(from: wireJSON(maxScrollback: 100, scrollbackRange: 0..<100, historyRows: 100, live0: "live-0"), previous: f0)
        #expect(f1.openingHistory != nil)
        let f2 = try CmuxGrid.decodeWire(from: wireJSON(maxScrollback: 10, scrollbackRange: 90..<100, historyRows: 100, live0: "live-0"), previous: f1)
        #expect(f2.openingHistory != nil)
        #expect(f2.scrollbackRows == 10)
        #expect(f2.hydratedScrollbackRows == 100)

        var store = TerminalRowStore()
        // Initial ingest with f2 triggers full rebuild and hydrates all 100 opening history rows.
        _ = store.ingest(f2)
        #expect(store.bodyRows.count == 102)
        #expect(store.bodyRows[0].plainText == "hist-0")
        #expect(store.bodyRows[99].plainText == "hist-99")

        // Identical frame takes delta == 0 incremental fast path (zero dirty rows).
        let f3 = try CmuxGrid.decodeWire(from: wireJSON(maxScrollback: 10, scrollbackRange: 90..<100, historyRows: 100, live0: "live-0"), previous: f2)
        #expect(f3.hydratedScrollbackRows == 100)
        let noop = store.ingest(f3)
        #expect(noop.dirtyRowRange == nil)
        #expect(store.bodyRows.count == 102)

        // Single live-row change dirties only row 100 without rebuilding history.
        let f4 = try CmuxGrid.decodeWire(from: wireJSON(maxScrollback: 10, scrollbackRange: 90..<100, historyRows: 100, live0: "spin-1"), previous: f3)
        let tick = store.ingest(f4)
        #expect(tick.dirtyRowRange == 100..<101)
        #expect(store.bodyRows.count == 102)
        #expect(store.bodyRows[0].plainText == "hist-0")
        #expect(store.bodyRows[100].plainText == "spin-1")
    }

    @MainActor
    @Test("Long-press word selection, multi-row drag copy, and row-shift adjustment work in scrollback")
    func historyScrollViewLongPressWordSelectionMultiRowCopyAndShiftTracking() {
        let historyView = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 64))
        historyView.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 40,
            rows: 4,
            fontSize: 12,
            fontFamily: nil,
            theme: .default)

        let sb = [
            "alpha beta_two gamma",
            "second row delta",
        ]
        let live = [
            "third row omega",
            "fourth row end",
            "fifth row",
            "sixth row",
        ]
        historyView.ingest(Self.makeGrid(screen: .primary, columns: 40, rows: live, scrollback: sb, historyRows: 2))
        historyView.isHidden = false
        historyView.layoutIfNeeded()
        historyView.scrollView.contentOffset = .zero

        var copied: [String] = []
        var menuRects: [CGRect] = []
        historyView.copyText = { copied.append($0) }
        historyView.onSelectionMenuRequested = { menuRects.append($0) }

        #expect(historyView.beginSelection(at: CGPoint(x: 68, y: 8)))
        #expect(historyView.selectedText == "beta_two")

        historyView.updateSelection(at: CGPoint(x: 76, y: 24))
        #expect(historyView.selectedText == "beta_two gamma\nsecond row")

        historyView.endSelection()
        #expect(menuRects.count == 1)
        #expect(!menuRects[0].isEmpty)

        #expect(historyView.copySelection() == "beta_two gamma\nsecond row")
        #expect(copied == ["beta_two gamma\nsecond row"])
        #expect(!historyView.hasSelection)

        #expect(historyView.beginSelection(at: CGPoint(x: 12, y: 8)))
        historyView.reset()
        #expect(!historyView.hasSelection)

        let altView = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 160))
        altView.isDirectMode = true
        altView.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 40,
            rows: 10,
            fontSize: 12,
            fontFamily: nil,
            theme: .default)
        let alt1 = (10..<20).map { "line \($0) word\($0)" }
        let alt2 = (5..<15).map { "line \($0) word\($0)" }
        altView.ingest(Self.makeGrid(screen: .alternate, columns: 40, rows: alt1, tracksMouse: true))
        altView.layoutIfNeeded()
        #expect(altView.beginSelection(at: CGPoint(x: 8 * 8 + 4, y: 2 * 16 + 8)))
        #expect(altView.selectedText == "word12")
        altView.ingest(Self.makeGrid(screen: .alternate, columns: 40, rows: alt2, tracksMouse: true))
        #expect(altView.selectedText == "word12")
    }

    @MainActor
    @Test("Selection survives pinned-band discovery, dock shrink, and snapToLiveBottom without crashing")
    func selectionHandlesPinnedDiscoveryDockShrinkAndSnapSafely() async throws {
        let discoverView = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 384, height: 24 * 16))
        discoverView.isDirectMode = true
        discoverView.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: 24,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)
        let dock = ["────────────", "> prompt", "context 12%", "status idle bar"]
        let frame1 = (0..<20).map { "transcript entry \($0)" } + dock
        let frame2 = (1..<21).map { "transcript entry \($0)" } + dock
        discoverView.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: frame1, tracksMouse: true))
        discoverView.layoutIfNeeded()
        #expect(discoverView.beginSelection(at: CGPoint(x: 64, y: 23 * 16 + 8)))
        discoverView.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: frame2, tracksMouse: true))
        discoverView.layoutIfNeeded()
        #expect(discoverView.store.pinnedBottomRows.count == dock.count)

        let shrinkView = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 384, height: 24 * 16))
        shrinkView.isDirectMode = true
        shrinkView.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: 24,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)
        let tallDock = [
            "────────────", "checklist 1", "checklist 2", "checklist 3",
            "checklist 4", "────────────", "> prompt", "status bar",
        ]
        let shortDock = ["────────────", "> prompt", "context 12%", "status bar"]
        let t1 = (0..<16).map { "msg \($0)" } + tallDock
        let t2 = (1..<17).map { "msg \($0)" } + tallDock
        let t3 = (2..<22).map { "msg \($0)" } + shortDock
        shrinkView.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: t1, tracksMouse: true))
        shrinkView.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: t2, tracksMouse: true))
        shrinkView.layoutIfNeeded()
        #expect(shrinkView.beginSelection(at: CGPoint(x: 40, y: 23 * 16 + 8)))
        shrinkView.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: t3, tracksMouse: true))
        shrinkView.layoutIfNeeded()

        let headerView = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 384, height: 20 * 16))
        headerView.isDirectMode = true
        headerView.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: 20,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)
        let header = ["HEADER ONE", "HEADER TWO"]
        let h1 = header + (0..<18).map { "transcript entry number \($0)" }
        let h2 = header + (1..<19).map { "transcript entry number \($0)" }
        headerView.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: h1, tracksMouse: true))
        headerView.layoutIfNeeded()
        #expect(headerView.beginSelection(at: CGPoint(x: 17 * 8 + 4, y: 10 * 16 + 8)))
        #expect(headerView.selectedText == "number")
        headerView.updateSelection(at: CGPoint(x: 25 * 8 + 4, y: 10 * 16 + 8))
        let beforePin = headerView.selectedText
        headerView.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: h2, tracksMouse: true))
        headerView.layoutIfNeeded()
        #expect(headerView.store.pinnedTopRows.count == 2)
        #expect(headerView.selectedText == beforePin)

        let viewportRows = 20
        let footer = ["────────────", "> prompt"]
        let history = (0..<40).map { "transcript-\($0)" }
        let snapView = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        snapView.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)
        let liveAtBottom = Array(history[22..<40]) + footer
        let scrolledBody = Array(history[10..<27]) + ["                  ↓ 12 lines"]
        snapView.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: liveAtBottom, tracksMouse: true))
        snapView.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: scrolledBody + footer, tracksMouse: true))
        snapView.isHidden = false
        snapView.scrollView.contentOffset = CGPoint(x: 0, y: snapView.maxOffsetY)
        snapView.layoutIfNeeded()
        #expect(snapView.beginSelection(at: CGPoint(x: 40, y: 16 * 16 + 8)))
        snapView.onRequestRemoteScroll = { _, _ in }
        snapView.scrollViewWillBeginDragging(snapView.scrollView)
        snapView.scrollView.contentOffset = CGPoint(x: 0, y: snapView.maxOffsetY)
        snapView.scrollViewDidScroll(snapView.scrollView)
        snapView.scrollViewDidEndDragging(snapView.scrollView, willDecelerate: false)
        let deadline = ContinuousClock.now + .seconds(4)
        while (snapView.store.distanceFromLiveBottom > 0 || snapView.store.remoteScrollBackLines != nil),
              ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(snapView.store.remoteScrollBackLines == nil)
    }

    @MainActor
    @Test("In-scrollback Find searches case-insensitively, highlights, wraps next/prev, and survives prepends")
    func historyScrollViewFindMatchesHighlightsAndJumpsAcrossScrollback() {
        let historyView = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 80))
        historyView.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 40,
            rows: 5,
            fontSize: 12,
            fontFamily: nil,
            theme: .default)

        var sb = (0..<40).map { "line \($0) ordinary" }
        sb[3] = "early ERROR token"
        sb[20] = "middle error and Error"
        sb[38] = "late 漢 ERROR"
        let live = (0..<5).map { "live \($0)" }
        historyView.ingest(Self.makeGrid(screen: .primary, columns: 40, rows: live, scrollback: sb, historyRows: 40))

        var stateEvents: [(Int?, Int)] = []
        historyView.onFindStateChanged = { idx, total in stateEvents.append((idx, total)) }

        let total = historyView.find("error", scrollToMatch: true, animated: false)
        #expect(total == 4)
        #expect(!historyView.isHidden)
        #expect(historyView.findMatches.count == 4)
        #expect(historyView.currentFindMatch?.row == 38)
        #expect(historyView.currentFindMatch?.columnRange == 8..<13)

        let wrapped = historyView.findNext(animated: false)
        #expect(wrapped?.row == 3)
        #expect(historyView.scrollView.contentOffset.y < 100)

        #expect(historyView.findNext(animated: false)?.columnRange == 7..<12)
        #expect(historyView.findNext(animated: false)?.columnRange == 17..<22)

        #expect(historyView.findPrevious(animated: false)?.columnRange == 7..<12)

        historyView.clearFind()
        #expect(historyView.findMatches.isEmpty)
        #expect(historyView.currentFindMatchIndex == nil)
        #expect(stateEvents.last?.0 == nil && stateEvents.last?.1 == 0)

        let altFind = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 160))
        altFind.isDirectMode = true
        altFind.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 40,
            rows: 10,
            fontSize: 12,
            fontFamily: nil,
            theme: .default)
        let altFrame1 = (10..<20).map { $0 == 14 ? "hit needle fourteen" : "plain row \($0)" }
        let altFrame2 = (5..<15).map { $0 == 5 || $0 == 14 ? "hit needle \($0)" : "plain row \($0)" }
        altFind.ingest(Self.makeGrid(screen: .alternate, columns: 40, rows: altFrame1, tracksMouse: true))
        #expect(altFind.find("needle", scrollToMatch: false, animated: false) == 1)
        #expect(altFind.currentFindMatch?.row == 4)
        altFind.ingest(Self.makeGrid(screen: .alternate, columns: 40, rows: altFrame2, tracksMouse: true))
        #expect(altFind.findMatches.count == 2)
        #expect(altFind.currentFindMatch?.row == 9)
        #expect(altFind.currentFindMatch?.columnRange == 4..<10)
    }

    @MainActor
    @Test("HeelerTerminalView exposes Find via Cmd+F keyCommand and visible Find button")
    func terminalViewOpensAndDismissesHistoryFindThroughRealEntryPoints() throws {
        let terminalView = HeelerTerminalView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 600),
            onSizeChanged: nil,
            onViewportTextChanged: nil,
            onSend: nil,
            onScroll: nil,
            onPaste: nil,
            theme: .default,
            fontSize: 13,
            fontFamily: nil,
            clipboard: .system)
        #expect(terminalView.keyCommands?.contains {
            $0.input == "f" && $0.modifierFlags == .command
        } != true)

        terminalView.historyScrollView.ingest(
            Self.makeGrid(screen: .primary, columns: 40, rows: ["ready"], scrollback: ["history"], historyRows: 1))
        let findCommand = try #require(terminalView.keyCommands?.first {
            $0.input == "f" && $0.modifierFlags == .command
        })
        let findButton = try #require(terminalView.subviews.compactMap { $0 as? UIButton }.first {
            $0.accessibilityIdentifier == "terminal.history.find.button"
        })
        #expect(findButton.isHidden)

        terminalView.historyScrollView.isHidden = false
        terminalView.layoutIfNeeded()
        #expect(!findButton.isHidden)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.addSubview(terminalView)
        window.makeKeyAndVisible()
        defer {
            terminalView.removeFromSuperview()
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }

        findButton.sendActions(for: .touchUpInside)
        let barAfterButton = try #require(
            terminalView.subviews.first { $0 is TerminalHistoryFindBar } as? TerminalHistoryFindBar)
        #expect(!barAfterButton.isHidden)
        #expect(findButton.isHidden)

        let doneButton = try #require(
            barAfterButton.subviews.flatMap(\.subviews).compactMap { $0 as? UIButton }.first {
                $0.accessibilityIdentifier == "terminal.history.find.done"
            })
        doneButton.sendActions(for: .touchUpInside)
        #expect(!terminalView.subviews.contains { $0 is TerminalHistoryFindBar })
        #expect(!findButton.isHidden)

        if let action = findCommand.action {
            UIApplication.shared.sendAction(action, to: terminalView, from: findCommand, for: nil)
        }
        #expect(terminalView.subviews.contains { $0 is TerminalHistoryFindBar })
        terminalView.dismissHistoryFind()
    }

    @MainActor
    @Test("Stalled downward scroll with remoteScrollBackLines badge snaps cleanly back to live bottom")
    func stalledDownwardScrollWithRemoteBadgeSnapsCleanlyToLiveBottom() async throws {
        let viewportRows = 20
        let footer = ["────────────", "> prompt"]
        let history = (0..<40).map { "transcript-\($0)" }
        let host = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: CGFloat(viewportRows) * 16))
        host.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 48,
            rows: viewportRows,
            fontSize: 13,
            fontFamily: nil,
            theme: .default)

        // Remote reports a live bottom, then scrolls up leaving a persistent `↓ 12 lines` badge.
        let liveAtBottom = Array(history[22..<40]) + footer
        let scrolledBody = Array(history[10..<27]) + ["                  ↓ 12 lines"]
        host.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: liveAtBottom, tracksMouse: true))
        host.ingest(Self.makeGrid(screen: .alternate, columns: 48, rows: scrolledBody + footer, tracksMouse: true))
        #expect(host.store.remoteScrollBackLines == 12)
        #expect(host.store.distanceFromLiveBottom > 0)

        var requests: [(older: Bool, lines: Int)] = []
        host.onRequestRemoteScroll = { older, lines in
            requests.append((older, lines))
        }

        // User scrolls back to the bottom of the phone canvas, then the remote stops advancing
        // while keeping the stale `↓ 12 lines` badge stuck on screen.
        host.scrollViewWillBeginDragging(host.scrollView)
        host.scrollView.contentOffset = CGPoint(x: 0, y: host.maxOffsetY)
        host.scrollViewDidScroll(host.scrollView)
        host.scrollViewDidEndDragging(host.scrollView, willDecelerate: false)

        let deadline = ContinuousClock.now + .seconds(4)
        while (host.store.distanceFromLiveBottom > 0 || host.store.remoteScrollBackLines != nil),
              ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(30))
        }

        #expect(host.store.distanceFromLiveBottom == 0)
        #expect(host.store.remoteScrollBackLines == nil)
        #expect(host.isHidden)
        #expect(!requests.isEmpty)
        #expect(requests.allSatisfy { !$0.older })
    }
}
