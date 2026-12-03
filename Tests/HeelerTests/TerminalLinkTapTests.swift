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

        view.terminalDidRequestOpenURL("javascript:alert(1)", kind: .osc8)
        view.terminalDidRequestOpenURL("file:///Users/test", kind: .osc8)
        view.terminalDidRequestOpenURL("https://herdr.dev/docs", kind: .osc8)

        #expect(prompted == [URL(string: "https://herdr.dev/docs")!])
    }
}
