import Foundation
import Testing
import UIKit

@testable import Heeler

@MainActor
@Suite("Terminal link tap")
struct TerminalLinkTapTests {
    @Test("Detects single-line HTTP and HTTPS URLs at tapped cells and rejects misses")
    func singleLineDetectionAndMisses() {
        let lines = [
            "build ok see https://example.com/docs/getting-started?v=2#install now",
            "local server http://localhost:8080/healthz ready",
        ]

        let httpsStart = lines[0].range(of: "https://")!.lowerBound
        let httpsColumn = lines[0].distance(from: lines[0].startIndex, to: httpsStart)
        let httpsEnd = lines[0].range(of: "now")!.lowerBound
        let httpsLastColumn = lines[0].distance(from: lines[0].startIndex, to: httpsEnd) - 2

        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 0, column: httpsColumn, gridColumns: 80)
                == URL(string: "https://example.com/docs/getting-started?v=2#install")
        )
        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 0, column: httpsLastColumn, gridColumns: 80)
                == URL(string: "https://example.com/docs/getting-started?v=2#install")
        )
        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 0, column: httpsColumn - 1, gridColumns: 80)
                == nil
        )
        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 0, column: httpsLastColumn + 2, gridColumns: 80)
                == nil
        )
        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 0, column: 200, gridColumns: 80)
                == nil
        )

        let httpStart = lines[1].range(of: "http://")!.lowerBound
        let httpColumn = lines[1].distance(from: lines[1].startIndex, to: httpStart)
        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 1, column: httpColumn + 10, gridColumns: 80)
                == URL(string: "http://localhost:8080/healthz")
        )
    }

    @Test("Joins soft-wrapped URLs across full terminal rows and ignores separate lines")
    func wrappedURLAcrossRows() {
        let prefix = "see "
        let upperURL = "https://example.com/very/long/path/"
        let upperLine = prefix + upperURL
        let lowerURL = "segment/report.json?full=true"
        let lowerLine = lowerURL + " done"
        let columns = upperLine.count

        let firstRowHit = TerminalLinkPolicy.url(
            inViewportLines: [upperLine, lowerLine],
            atRow: 0,
            column: columns - 1,
            gridColumns: columns)
        let secondRowHit = TerminalLinkPolicy.url(
            inViewportLines: [upperLine, lowerLine],
            atRow: 1,
            column: 4,
            gridColumns: columns)

        let expected = URL(string: "https://example.com/very/long/path/segment/report.json?full=true")
        #expect(firstRowHit == expected)
        #expect(secondRowHit == expected)

        // When the upper line stops short of `gridColumns`, the next line is a separate line.
        let nonWrappedSecondRow = TerminalLinkPolicy.url(
            inViewportLines: [upperLine, lowerLine],
            atRow: 1,
            column: 4,
            gridColumns: columns + 1)
        #expect(nonWrappedSecondRow == nil)
    }

    @Test("Strips trailing punctuation and unbalanced brackets while preserving balanced parens")
    func trailingPunctuationAndBalancedParens() {
        let lines = [
            "Read (https://en.wikipedia.org/wiki/Swift_(programming_language)).",
            "Check https://example.com/a, then https://example.com/b]; ok!",
        ]

        let wikiColumn = lines[0].distance(
            from: lines[0].startIndex,
            to: lines[0].range(of: "https://")!.lowerBound)
        let wikiEndColumn = lines[0].count - 2 // trailing ")."
        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 0, column: wikiColumn + 12, gridColumns: 120)
                == URL(string: "https://en.wikipedia.org/wiki/Swift_(programming_language)")
        )
        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 0, column: wikiEndColumn, gridColumns: 120)
                == nil
        )

        let bColumn = lines[1].distance(
            from: lines[1].startIndex,
            to: lines[1].range(of: "https://example.com/b")!.lowerBound)
        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 1, column: bColumn + 2, gridColumns: 120)
                == URL(string: "https://example.com/b")
        )
    }

    @Test("Rejects non-HTTP(S) and malformed schemes")
    func rejectsDisallowedSchemes() {
        let lines = [
            "javascript:alert(1) file:///etc/passwd ftp://example.com/a",
            "javascript:https://example.com/nested file:///https://example.com/path https://",
        ]

        for row in lines.indices {
            for col in 0 ..< lines[row].count {
                #expect(
                    TerminalLinkPolicy.url(inViewportLines: lines, atRow: row, column: col, gridColumns: 120) == nil,
                    "Expected nil at row \(row) col \(col)"
                )
            }
        }
        #expect(TerminalLinkPolicy.url(for: "javascript:alert(1)") == nil)
        #expect(TerminalLinkPolicy.url(for: "file:///etc/hosts") == nil)
        #expect(TerminalLinkPolicy.url(for: "https://") == nil)
    }

    @Test("Prompt state opens URL only when confirmed and clears on cancel")
    func promptStateConfirmationAndCancel() throws {
        let state = TerminalLinkPromptState()
        var opened: [URL] = []
        let target = try #require(URL(string: "https://example.com/pull/42"))

        state.request(target)
        #expect(state.pending?.url == target)

        state.cancel()
        #expect(state.pending == nil)
        state.confirm { opened.append($0) }
        #expect(opened.isEmpty)

        state.request(target)
        state.confirm { opened.append($0) }
        #expect(state.pending == nil)
        #expect(opened == [target])
    }

    @Test("OSC 8 terminal open-URL delegate filters schemes before prompting")
    func terminalDelegateFiltersSchemes() {
        let view = TerminalScreenView.makeConfiguredTerminal()
        var prompted: [URL] = []
        view.onOpenLink = { prompted.append($0) }

        view.terminalDidRequestOpenURL("javascript:alert(1)", kind: .text)
        view.terminalDidRequestOpenURL("file:///Users/test", kind: .text)
        view.terminalDidRequestOpenURL("https://herdr.dev/docs", kind: .text)

        #expect(prompted == [URL(string: "https://herdr.dev/docs")!])
    }

    @Test("Decodes OSC 8 file:// media URLs and rejects remote, non-media, and web URLs")
    func osc8FileMediaURLs() {
        #expect(
            TerminalLinkPolicy.mediaPath(for: "file:///var/folders/xx/image.png")
                == "/var/folders/xx/image.png"
        )
        #expect(
            TerminalLinkPolicy.mediaPath(for: "file://localhost/tmp/a%20b.jpg")
                == "/tmp/a b.jpg"
        )
        #expect(
            TerminalLinkPolicy.mediaPath(for: "file:///tmp/shot%20(1).PNG")
                == "/tmp/shot (1).PNG"
        )
        #expect(TerminalLinkPolicy.mediaPath(for: "file://remote.example/tmp/a.png") == nil)
        #expect(TerminalLinkPolicy.mediaPath(for: "file:///tmp/a.png?token=1") == nil)
        #expect(TerminalLinkPolicy.mediaPath(for: "file:///etc/passwd") == nil)
        #expect(TerminalLinkPolicy.mediaPath(for: "file:///tmp/foo.swift") == nil)
        #expect(TerminalLinkPolicy.mediaPath(for: "https://example.com/a.png") == nil)
        #expect(TerminalLinkPolicy.mediaPath(for: "//example.com/a.png") == nil)
    }

    @Test("Detects plain, home-relative, quoted, bracketed, and markdown media paths")
    func plainHomeAndWrappedMediaPunctuation() {
        let lines = [
            "Saved /var/folders/ab/cd/image.png: and ~/Desktop/test.webp ok",
            "See \"/tmp/quoted.png\" or (file:///path/img.png) or [shot.png](file:///tmp/shot.png).",
        ]

        let varStart = lines[0].distance(
            from: lines[0].startIndex,
            to: lines[0].range(of: "/var/folders/ab/cd/image.png")!.lowerBound)
        let colonColumn = lines[0].distance(
            from: lines[0].startIndex,
            to: lines[0].range(of: ":")!.lowerBound)
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: 0, column: varStart + 4, gridColumns: 120)
                == "/var/folders/ab/cd/image.png"
        )
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: 0, column: colonColumn, gridColumns: 120)
                == nil
        )

        let homeStart = lines[0].distance(
            from: lines[0].startIndex,
            to: lines[0].range(of: "~/Desktop/test.webp")!.lowerBound)
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: 0, column: homeStart + 2, gridColumns: 120)
                == "~/Desktop/test.webp"
        )

        let quotedStart = lines[1].distance(
            from: lines[1].startIndex,
            to: lines[1].range(of: "/tmp/quoted.png")!.lowerBound)
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: 1, column: quotedStart - 1, gridColumns: 120)
                == nil
        )
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: 1, column: quotedStart + 5, gridColumns: 120)
                == "/tmp/quoted.png"
        )

        let parenFileStart = lines[1].distance(
            from: lines[1].startIndex,
            to: lines[1].range(of: "file:///path/img.png")!.lowerBound)
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: 1, column: parenFileStart - 1, gridColumns: 120)
                == nil
        )
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: 1, column: parenFileStart + 6, gridColumns: 120)
                == "/path/img.png"
        )

        let markdownFileStart = lines[1].distance(
            from: lines[1].startIndex,
            to: lines[1].range(of: "file:///tmp/shot.png")!.lowerBound)
        let markdownCloseParen = markdownFileStart + "file:///tmp/shot.png".count
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: 1, column: markdownFileStart + 8, gridColumns: 120)
                == "/tmp/shot.png"
        )
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: 1, column: markdownCloseParen, gridColumns: 120)
                == nil
        )
    }

    @Test("Joins soft-wrapped media paths across three terminal rows")
    func wrappedMediaPathAcrossThreeRows() {
        let row0 = "out /var/folders/ab/"
        let row1 = "cdefghijklmnopqrstuv"
        let row2 = "/final_shot.png done"
        let columns = row0.count
        let expected = "/var/folders/ab/cdefghijklmnopqrstuv/final_shot.png"

        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: [row0, row1, row2], atRow: 0, column: columns - 1, gridColumns: columns)
                == expected
        )
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: [row0, row1, row2], atRow: 1, column: 10, gridColumns: columns)
                == expected
        )
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: [row0, row1, row2], atRow: 2, column: 5, gridColumns: columns)
                == expected
        )
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: [row0, row1, row2], atRow: 0, column: 1, gridColumns: columns)
                == nil
        )
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: [row0, row1, row2], atRow: 2, column: row2.count - 1, gridColumns: columns)
                == nil
        )
        #expect(
            TerminalLinkPolicy.mediaPath(inViewportLines: [row0, row1, row2], atRow: 1, column: 10, gridColumns: columns + 1)
                == nil
        )
    }

    @Test("Rejects non-media files and keeps web image URLs on the web URL path")
    func rejectsNonMediaAndKeepsWebImageURLsSeparate() {
        let lines = [
            "/etc/passwd /tmp/foo.swift /tmp/run.sh //example.com/a.png",
            "https://example.com/a.png javascript:file:///tmp/a.png",
        ]

        for row in lines.indices {
            for col in 0 ..< lines[row].count {
                #expect(
                    TerminalLinkPolicy.mediaPath(inViewportLines: lines, atRow: row, column: col, gridColumns: 120) == nil,
                    "Expected nil mediaPath at row \(row) col \(col)"
                )
            }
        }

        #expect(
            TerminalLinkPolicy.url(inViewportLines: lines, atRow: 1, column: 10, gridColumns: 120)
                == URL(string: "https://example.com/a.png")
        )
    }

    @Test("Does not join a wrapped URL into a following bullet line")
    func doesNotJoinURLIntoFollowingBulletLine() {
        let lines = [
            "  https://github.com/beamivalice/sushi/pull/1277",
            "  • mlx-router #39 (b7e0a36, live prefill)",
        ]
        let col = lines[0].count - 3
        let resolved = TerminalLinkPolicy.url(inViewportLines: lines, atRow: 0, column: col, gridColumns: 52)
        #expect(resolved == URL(string: "https://github.com/beamivalice/sushi/pull/1277"))

        // Even without whitespace between URL and bullet glyph, terminate cleanly.
        let adjacent = ["https://github.com/beamivalice/sushi/pull/1277•next"]
        let adjacentResolved = TerminalLinkPolicy.url(inViewportLines: adjacent, atRow: 0, column: 10, gridColumns: 80)
        #expect(adjacentResolved == URL(string: "https://github.com/beamivalice/sushi/pull/1277"))
    }

    @Test("Does not join a wrapped URL into a following parenthetical or bracket line")
    func doesNotJoinURLIntoFollowingOpenerLine() {
        for nextLine in [
            "  (feat/solver-core -> main, HEAD 20045bf).",
            "  [details] more text",
            "  {json: true}",
        ] {
            let lines = [
                "  PR #42 is open: https://github.com/CommunityServe/mlx-router/pull/42",
                nextLine,
            ]
            let resolved = TerminalLinkPolicy.url(inViewportLines: lines, atRow: 0, column: 40, gridColumns: 72)
            #expect(resolved == URL(string: "https://github.com/CommunityServe/mlx-router/pull/42"))
        }
    }

    @Test("OSC 8 delegate routes local media links to onOpenHostMedia without prompting web open")
    func terminalDelegateRoutesOSC8MediaLinks() {
        let view = TerminalScreenView.makeConfiguredTerminal()
        var openedURLs: [URL] = []
        var openedMedia: [String] = []
        view.onOpenLink = { openedURLs.append($0) }
        view.onOpenHostMedia = { openedMedia.append($0) }

        view.terminalDidRequestOpenURL("file:///var/folders/xx/image.png", kind: .text)
        view.terminalDidRequestOpenURL("file://localhost/tmp/a%20b.jpg", kind: .text)
        view.terminalDidRequestOpenURL("file:///etc/passwd", kind: .text)
        view.terminalDidRequestOpenURL("file:///tmp/foo.swift", kind: .text)
        view.terminalDidRequestOpenURL("https://example.com/a.png", kind: .text)
        view.terminalDidRequestOpenURL("javascript:alert(1)", kind: .text)

        #expect(openedURLs == [URL(string: "https://example.com/a.png")!])
        #expect(openedMedia == ["/var/folders/xx/image.png", "/tmp/a b.jpg"])
    }

    @Test("Antigravity binding poll backs off from 2s to 15s once bound")
    func antigravityPollIntervalBackoff() {
        #expect(AgentDetailView.antigravityPollInterval(isBound: false) == .seconds(2))
        #expect(AgentDetailView.antigravityPollInterval(isBound: true) == .seconds(15))
    }

    @Test("Background work static arc keeps Equatable identity across timer ticks")
    func backgroundWorkArcEquatable() {
        #expect(
            ChatBackgroundWorkSpinningArc(size: 15, lineWidth: 2)
                == ChatBackgroundWorkSpinningArc(size: 15, lineWidth: 2)
        )
        #expect(
            ChatBackgroundWorkSpinningArc(size: 13, lineWidth: 2)
                != ChatBackgroundWorkSpinningArc(size: 15, lineWidth: 2)
        )
    }

    @Test("Joins OMP-style padded, zero-indent right-margined, and box-bordered multi-line URLs")
    func ompPaddedMultiLineWrappedURLAndBoxGutter() throws {
        let part1 = "https://eu-west-1.signin.aws/platform/authorize?request_uri=urn%3Aietf%3Aparams%3Aoauth%3Arequest_uri%3AAAAAADmt"
        let part2 = "leS0xNTY2OTY3OTkzQQpJVy-dtdArhlSxoCjp-NpyS1vn3_pOt1RWDr_y7jhDp3ChqTQy4-lSANdlDzWlC3F8pl5UHPQNFFPvmuxbFLfxHi9kSf"
        let part3 = "m1SZDJWhqYYiaiRh19VBQashg2RwvxarTbxvC29MvZv3Kxn8jL5VpUDJ4rVBQdlKZNBjeWurajOsA0Eckk1z7u6v8hIeYaho9qVWsPEPLjVMrVT"
        let part4 = "tailSegment99"
        let expected = try #require(URL(string: part1 + part2 + part3 + part4))

        // 1. OMP padded layout: 2-space left margin, right margin (< gridColumns).
        let paddedLines = [
            "  Fresh tt-dev AWS SSO link:",
            "",
            "  " + part1,
            "  " + part2,
            "  " + part3,
            "  " + part4,
        ]
        for row in 2 ... 5 {
            let hit = TerminalLinkPolicy.url(
                inViewportLines: paddedLines,
                atRow: row,
                column: 6,
                gridColumns: 116)
            #expect(hit == expected, "Expected full URL when tapping row \(row)")
        }
        // Tapping the leading left margin on a continuation row should not trigger the link.
        #expect(
            TerminalLinkPolicy.url(inViewportLines: paddedLines, atRow: 3, column: 0, gridColumns: 116) == nil)
        // Tapping past the end of the final wrapped row should not trigger the link.
        #expect(
            TerminalLinkPolicy.url(inViewportLines: paddedLines, atRow: 5, column: 30, gridColumns: 116) == nil)

        // 2. Zero-indent right-margined bare URL (0 left margin, 4 cols right margin).
        let unindentedLines = [part1, part2, part3, part4]
        for row in unindentedLines.indices {
            #expect(
                TerminalLinkPolicy.url(
                    inViewportLines: unindentedLines,
                    atRow: row,
                    column: 5,
                    gridColumns: 116) == expected)
        }

        // 3. Box-bordered TUI lines (`│ ` prefix).
        let boxedLines = [
            "│ " + part1,
            "│ " + part2,
            "│ " + part3,
            "│ " + part4,
        ]
        #expect(
            TerminalLinkPolicy.url(inViewportLines: boxedLines, atRow: 2, column: 10, gridColumns: 116) == expected)

        // 4. Two independent indented URLs stacked vertically must never merge.
        let stackedURLs = [
            "  https://first.example.com/some/very/long/path/that/nears/margin/item-one",
            "  https://second.example.com/some/very/long/path/that/nears/margin/item-two",
        ]
        #expect(
            TerminalLinkPolicy.url(inViewportLines: stackedURLs, atRow: 0, column: 10, gridColumns: 76)
                == URL(string: "https://first.example.com/some/very/long/path/that/nears/margin/item-one"))
        #expect(
            TerminalLinkPolicy.url(inViewportLines: stackedURLs, atRow: 1, column: 10, gridColumns: 76)
                == URL(string: "https://second.example.com/some/very/long/path/that/nears/margin/item-two"))

        // 5. AttachLinkIndex.receiveViewportText replaces the truncated prefix with the full joined URL.
        let index = AttachLinkIndex()
        index.receiveViewportText(paddedLines.joined(separator: "\n"))
        #expect(index.links.map(\.url) == [expected])
    }

    @Test("Resolves wrapped URLs tapped while scrolled up in TerminalHistoryScrollView")
    func historyScrollViewLinkTapWhileScrolledUp() throws {
        let part1 = "https://eu-west-1.signin.aws/platform/authorize?request_uri=urn%3Aietf%3Aparams%3Aoauth%3Arequest_uri%3AAAAAADmt"
        let part2 = "leS0xNTY2OTY3OTkzQQpJVy-dtdArhlSxoCjp-NpyS1vn3_pOt1RWDr_y7jhDp3ChqTQy4-lSANdlDzWlC3F8pl5UHPQNFFPvmuxbFLfxHi9kSf"
        let part3 = "tail99"
        let expected = try #require(URL(string: part1 + part2 + part3))

        let scrollback = [
            "  Fresh AWS SSO link:",
            "  " + part1,
            "  " + part2,
            "  " + part3,
        ] + (0 ..< 20).map { "  older line \($0)" }
        let liveRows = (0 ..< 10).map { "  live line \($0)" }

        let sbSpans = scrollback.enumerated().map { idx, text in
            CmuxGrid.Span(row: idx, column: 0, text: text)
        }
        let liveSpans = liveRows.enumerated().map { idx, text in
            CmuxGrid.Span(row: idx, column: 0, text: text)
        }
        let grid = CmuxGrid(
            surfaceID: "surf-omp",
            renderEpoch: "epoch-1",
            columns: 116,
            rows: liveRows.count,
            isFull: true,
            activeScreen: .primary,
            modes: [],
            rowSpans: liveSpans,
            scrollbackSpans: sbSpans,
            scrollbackRows: scrollback.count,
            historyRows: UInt64(scrollback.count),
            rowSpaceRevision: 1,
            anchor: "screen")

        let historyView = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 928, height: 160))
        historyView.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: 116,
            rows: 10,
            fontSize: 12,
            fontFamily: nil,
            theme: .default)
        historyView.ingest(grid)
        historyView.layoutIfNeeded()
        // Scroll to the very top of history where the wrapped AWS SSO URL lives.
        historyView.isHidden = false
        historyView.scrollView.contentOffset = .zero

        // Row 2 is `"  " + part2` (y = 2 * 16 + 8 = 40, x = 8 * 8 + 4 = 68 -> col 8).
        let hit = try #require(historyView.visibleLinesAndCell(at: CGPoint(x: 68, y: 40)))
        let url = TerminalLinkPolicy.url(
            inViewportLines: hit.lines,
            atRow: hit.row,
            column: hit.column,
            gridColumns: hit.gridColumns)
        #expect(url == expected)
    }

    private func makeTerminalView(frame: CGRect, grid: CmuxGrid) -> HeelerTerminalView {
        let terminalView = HeelerTerminalView(
            frame: frame,
            onSizeChanged: nil,
            onViewportTextChanged: nil,
            onSend: nil,
            onScroll: nil,
            onPaste: nil,
            theme: .default,
            fontSize: 12,
            fontFamily: nil,
            clipboard: .system)
        terminalView.historyScrollView.frame = CGRect(origin: .zero, size: frame.size)
        terminalView.historyScrollView.updateMetrics(
            gridOrigin: .zero,
            cellSize: CGSize(width: 8, height: 16),
            columns: grid.columns,
            rows: grid.rows,
            fontSize: 12,
            fontFamily: nil,
            theme: .default)
        terminalView.historyScrollView.ingest(grid)
        terminalView.historyScrollView.isHidden = false
        terminalView.historyScrollView.layoutIfNeeded()
        return terminalView
    }

    @Test("HeelerTerminalView tap on visible history strictly allows http/https via confirmation prompt and rejects unsafe schemes")
    func historyScrollViewWebURLStrictlyEnforcesHTTPAndHTTPSOnly() throws {
        let rows = [
            "safe1 https://example.com/docs",
            "safe2 http://example.org/help",
            "bad1  javascript:alert(1)",
            "bad2  file:///var/empty/secret",
            "bad3  ssh://example.com",
            "bad4  data:text/html,hi",
            "bad5  ftp://example.com/file",
            "bad6  mailto:test@example.com",
        ]
        let grid = CmuxGrid(
            surfaceID: "surf-g8",
            renderEpoch: "epoch-1",
            columns: 80,
            rows: rows.count,
            isFull: true,
            activeScreen: .primary,
            modes: [],
            rowSpans: rows.enumerated().map { CmuxGrid.Span(row: $0.offset, column: 0, text: $0.element) },
            scrollbackSpans: [],
            scrollbackRows: 0,
            historyRows: 0,
            rowSpaceRevision: 1,
            anchor: "screen")

        let terminalView = makeTerminalView(frame: CGRect(x: 0, y: 0, width: 720, height: 128), grid: grid)

        let prompt = TerminalLinkPromptState()
        var opened: [URL] = []
        terminalView.onOpenLink = { url in prompt.request(url) }

        // Row 0: https://example.com/docs at col 10 -> x = 84, y = 8.
        let httpsPoint = CGPoint(x: 84, y: 8)
        #expect(terminalView.webURL(at: httpsPoint) == URL(string: "https://example.com/docs"))
        terminalView.handleTapPoint(httpsPoint)
        #expect(prompt.pending?.url == URL(string: "https://example.com/docs"))
        #expect(opened.isEmpty)
        prompt.confirm { opened.append($0) }
        #expect(opened == [try #require(URL(string: "https://example.com/docs"))])

        // Row 1: http://example.org/help at col 10 -> x = 84, y = 24.
        terminalView.handleTapPoint(CGPoint(x: 84, y: 24))
        #expect(prompt.pending?.url == URL(string: "http://example.org/help"))
        prompt.cancel()

        // Rows 2..7: every non-http(s) scheme must be rejected with zero prompts.
        for rowIdx in 2..<rows.count {
            let point = CGPoint(x: 84, y: CGFloat(rowIdx) * 16 + 8)
            #expect(terminalView.webURL(at: point) == nil, "row \(rowIdx) must not resolve as a web URL")
            terminalView.handleTapPoint(point)
            #expect(prompt.pending == nil)
        }

        // Blank right margin outside the 640pt history grid must never fall through to the obscured live terminal.
        let blankMarginPoint = CGPoint(x: 700, y: 8)
        #expect(terminalView.webURL(at: blankMarginPoint) == nil)
        terminalView.handleTapPoint(blankMarginPoint)
        #expect(prompt.pending == nil)
    }

    @Test("Tapping while selection is active clears selection without opening a link underneath")
    func historyScrollViewTapClearsSelectionBeforeOpeningLink() {
        let rows = ["visit https://example.com/page"]
        let grid = CmuxGrid(
            surfaceID: "surf-sel-tap",
            renderEpoch: "epoch-1",
            columns: 80,
            rows: 1,
            isFull: true,
            activeScreen: .primary,
            modes: [],
            rowSpans: [CmuxGrid.Span(row: 0, column: 0, text: rows[0])],
            scrollbackSpans: [],
            scrollbackRows: 0,
            historyRows: 0,
            rowSpaceRevision: 1,
            anchor: "screen")

        let terminalView = makeTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 16), grid: grid)

        var prompted: [URL] = []
        terminalView.onOpenLink = { prompted.append($0) }

        let linkPoint = CGPoint(x: 84, y: 8)
        #expect(terminalView.historyScrollView.beginSelection(at: linkPoint))
        #expect(terminalView.historyScrollView.hasSelection)
        terminalView.handleTapPoint(linkPoint)
        #expect(!terminalView.historyScrollView.hasSelection)
        #expect(prompted.isEmpty)
    }
}
