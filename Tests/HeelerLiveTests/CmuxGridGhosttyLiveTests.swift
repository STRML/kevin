import Foundation
import Testing
import UIKit

@testable import Heeler

/// Explicit opt-in only: the bytes `CmuxGridEncoder` writes for a cmux
/// `render_grid`, fed to Heeler's own Ghostty terminal and read back, compared
/// with the text the grid says. It needs no cmux and no network, and never runs
/// in the HeelerTests target (which hosts no UI) or in CI.
///
/// The grids are built here, sized to the terminal the window gives, so the
/// suite also reads back what the encoder's differential tests can only check
/// against their own model: Ghostty's cell widths for CJK, ZWJ emoji, VS16,
/// flags and combining marks, and its history after scrollback is pushed. It
/// prints the text it compares, which is synthetic.
///
/// ```sh
/// make test-app SCHEME=HeelerLiveTests \
///   SIM_DESTINATION='platform=iOS Simulator,id=<UDID>' \
///   TEST_SELECTOR='HeelerLiveTests/CmuxGridGhosttyLiveTests'
/// ```
@Suite("cmux grid paints read back from Ghostty", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct CmuxGridGhosttyLiveTests {
    private enum Reading {
        /// Everything the terminal holds, history first.
        case everything
        /// The visible screen only, for the alternate screen.
        case viewport
    }

    private struct Step {
        var name: String
        var grid: CmuxGrid
        var reading = Reading.everything
        var history: [[CmuxGrid.Span]] = []
    }

    @Test func ghosttyShowsWhatEachGridSays() async throws {
        let replica = try await GhosttyReplica.make()
        defer { replica.tearDown() }
        let columns = replica.grid.columns
        let rows = replica.grid.rows
        try #require(columns >= 40 && rows >= 12, "the terminal is \(columns)x\(rows); the cases need 40x12")
        print("cmux grid live: Ghostty is \(columns)x\(rows)")

        var encoder = CmuxGridEncoder()
        for step in steps(columns: columns, rows: rows) {
            let paint = encoder.encode(step.grid)
            if !paint.bytes.isEmpty { replica.terminal.receive(paint.bytes) }
            try await replica.waitForSettledText()
            let wanted = expectedLines(step, rows: rows)
            let read = step.reading == .viewport ? replica.viewportText() : replica.allText()
            let got = normalized(read.components(separatedBy: "\n"))
            print("cmux grid live: \(step.name) [\(paint.kind)] \(got == wanted ? "matches" : "DIFFERS")")
            #expect(got == wanted, Comment(rawValue: describe(step.name, got: got, wanted: wanted)))
        }
    }

    // MARK: The cases

    private func steps(columns: Int, rows: Int) -> [Step] {
        func span(_ row: Int, _ column: Int, _ text: String, _ width: Int, _ style: CmuxGrid.Style = .default)
            -> CmuxGrid.Span
        {
            .init(row: row, column: column, text: text, cellWidth: width, style: style)
        }
        func grid(_ spans: [CmuxGrid.Span], history: [[CmuxGrid.Span]] = [], alternate: Bool = false) -> CmuxGrid {
            CmuxGrid(
                surfaceID: "11111111-2222-3333-4444-555555555555", renderEpoch: "live", columns: columns, rows: rows,
                activeScreen: alternate ? .alternate : .primary, cursor: .init(row: 1, column: 2),
                rowSpans: spans, scrollbackSpans: history.enumerated().flatMap { line, spans in
                    spans.map { var placed = $0; placed.row = line; return placed }
                }, scrollbackRows: history.count)
        }
        let bold = CmuxGrid.Style(flags: [.bold])
        let color = CmuxGrid.Style(foreground: .rgb(.init(243, 139, 168)), background: .palette(4))
        let ascii = [
            span(0, 0, "first line", 10, bold), span(1, 0, "second ", 7), span(1, 7, "line", 4, color),
            span(2, 3, "indented", 8),
        ]
        var changed = ascii
        changed[3] = span(2, 3, "changed row", 11, color)

        let viewport = (0..<rows).map { [span($0, 0, "row \($0)", 5 + String($0).count - 1)] }
        let old = (0..<8).map { [span($0, 0, "history \($0)", 9)] }
        let grown = (0..<11).map { [span($0, 0, "history \($0)", 9 + ($0 >= 10 ? 1 : 0))] }
        let scrolled = (3..<(rows + 3)).enumerated().map { row, number in
            [span(row, 0, "row \(number)", 4 + String(number).count)]
        }
        let tui = [span(0, 0, "[ tui ]", 7, bold), span(3, 4, "item", 4), span(rows - 1, 0, "status", 6, color)]

        return [
            Step(name: "full paint", grid: grid(ascii)),
            Step(name: "diff: one row changed", grid: grid(changed)),
            Step(
                name: "CJK and fullwidth",
                grid: grid([
                    span(0, 0, "中文字", 6), span(0, 7, "x", 1), span(1, 0, "한글", 4), span(1, 5, "ａｂｃ", 6),
                    span(1, 12, "y", 1),
                ])),
            Step(
                name: "ZWJ emoji",
                grid: grid([
                    span(0, 0, "👨‍👩‍👧", 2), span(0, 3, "x", 1), span(1, 0, "👨‍👩‍👧‍👦", 2), span(1, 3, "y", 1),
                    span(2, 0, "👩🏽‍💻", 2), span(2, 3, "z", 1),
                ])),
            Step(
                name: "VS16",
                grid: grid([
                    span(0, 0, "❤️", 2), span(0, 3, "x", 1), span(1, 0, "☺️", 2), span(1, 3, "y", 1),
                ])),
            Step(
                name: "emoji modifier and VS15",
                grid: grid([
                    span(0, 0, "✌🏻", 2), span(0, 3, "x", 1), span(1, 0, "⚡\u{FE0E}", 1), span(1, 2, "y", 1),
                ])),
            Step(
                name: "flags",
                grid: grid([span(0, 0, "🇺🇸", 2), span(0, 3, "🇯🇵", 2), span(0, 6, "x", 1)])),
            Step(
                name: "combining marks",
                grid: grid([span(0, 0, "e\u{301}xa\u{308}\u{323}n\u{303}", 4), span(0, 5, "z", 1)])),
            Step(name: "scrollback pushed", grid: grid(viewport.flatMap { $0 }, history: old), history: old),
            Step(name: "scrollback grows", grid: grid(scrolled.flatMap { $0 }, history: grown), history: grown),
            Step(
                name: "alternate screen", grid: grid(tui, history: grown, alternate: true), reading: .viewport,
                history: grown),
            Step(name: "back to primary", grid: grid(scrolled.flatMap { $0 }, history: grown), history: grown),
        ]
    }

    // MARK: Comparing

    /// The text the grid says: the history lines, then the screen's rows.
    private func expectedLines(_ step: Step, rows: Int) -> [String] {
        var lines: [String] = []
        if step.reading == .everything { lines += step.history.map(line) }
        var screen = [String](repeating: "", count: rows)
        let byRow = Dictionary(grouping: step.grid.rowSpans, by: \.row)
        for (row, spans) in byRow where screen.indices.contains(row) { screen[row] = line(spans) }
        return normalized(lines + screen)
    }

    /// A row's spans laid at their columns, blanks between them.
    private func line(_ spans: [CmuxGrid.Span]) -> String {
        var text = ""
        var column = 0
        for span in spans.sorted(by: { $0.column < $1.column }) {
            text += String(repeating: " ", count: max(0, span.column - column)) + span.text
            column = span.column + (span.cellWidth ?? span.text.count)
        }
        return text
    }

    private func normalized(_ lines: [String]) -> [String] {
        var trimmed = lines.map { line -> String in
            var text = line
            while text.last?.isWhitespace == true { text.removeLast() }
            return text
        }
        while trimmed.last?.isEmpty == true { trimmed.removeLast() }
        return trimmed
    }

    private func describe(_ name: String, got: [String], wanted: [String]) -> String {
        var message = "\(name): Ghostty shows \(got.count) lines, the grid says \(wanted.count)"
        for index in 0..<max(got.count, wanted.count) {
            let have = index < got.count ? got[index] : "<none>"
            let want = index < wanted.count ? wanted[index] : "<none>"
            guard have != want else { continue }
            message += "\nline \(index): got \(have.debugDescription) (\(have.unicodeScalars.map { String($0.value, radix: 16) })) "
                + "wanted \(want.debugDescription)"
            break
        }
        return message
    }
}
