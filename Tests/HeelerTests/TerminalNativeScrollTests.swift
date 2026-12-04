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
        host.onRequestRemoteScroll = { older in requestedDirections.append(older) }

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

        let view = Color.black
            .ignoresSafeArea()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                ZStack(alignment: .top) {
                    AgentDetailHeaderBackdrop(color: .gray, top: 20)
                        .accessibilityElement()
                        .accessibilityLabel("HeaderBackdropProbe")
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

        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        window.layoutIfNeeded()

        var backdropFrame: CGRect?
        func find(_ obj: NSObject) {
            if obj.accessibilityLabel == "HeaderBackdropProbe", let view = obj as? UIView {
                backdropFrame = view.convert(view.bounds, to: window)
                return
            }
            if let els = obj.accessibilityElements {
                for case let child as NSObject in els {
                    if child.accessibilityLabel == "HeaderBackdropProbe" {
                        backdropFrame = child.accessibilityFrame
                        return
                    }
                    find(child)
                }
            }
            (obj as? UIView)?.subviews.forEach(find)
        }
        find(window)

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
}
