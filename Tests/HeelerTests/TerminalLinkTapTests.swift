import Foundation
import Testing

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
}
