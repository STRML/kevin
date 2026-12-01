import Foundation
import Testing

@testable import Heeler

/// Rows 3, 8 and 9 of the cmux failure matrix, at the encoder: a replay with no
/// grid, wide and combining cells, and the alternate screen.
@Suite("cmux grid encoder")
struct CmuxGridEncoderTests {
    private let escape = "\u{1B}"

    /// A terminal that follows the grid's size, as the app's terminal does.
    private func terminal(for grid: CmuxGrid) -> CmuxVTModel {
        CmuxVTModel(columns: grid.columns, rows: grid.rows)
    }

    @discardableResult
    private func paint(
        _ grid: CmuxGrid, with encoder: inout CmuxGridEncoder, on model: CmuxVTModel
    ) -> CmuxGridEncoder.Paint {
        if model.columns != grid.columns || model.rows != grid.rows {
            model.resize(columns: grid.columns, rows: grid.rows)
        }
        let result = encoder.encode(grid)
        model.feed(result.bytes)
        return result
    }

    private func expectScreen(_ model: CmuxVTModel, shows grid: CmuxGrid, historyCount: Int? = nil) {
        #expect(model.differences(from: CmuxVTExpectation(grid), historyCount: historyCount) == [])
    }

    private func frame(_ name: String) throws -> CmuxGrid {
        try #require(try CmuxGridFixture.synthetic().first { $0.name == name }?.grid)
    }

    // MARK: Decoding

    @Test("a captured grid decodes with its styles, modes, cursor and theme")
    func decodesCapture() throws {
        let grid = try #require(try CmuxGridFixture.grids("cmux-grid-shell.json").first)
        #expect(grid.columns == 111)
        #expect(grid.rows == 37)
        #expect(grid.activeScreen == .primary)
        #expect(grid.modes.count == 31)
        #expect(grid.modes.contains(.init(code: 2004, on: true)))
        #expect(grid.modes.contains(.init(code: 12, ansi: true, on: true)))
        #expect(grid.cursor == .init(row: 6, column: 56, visible: true, shape: .block, blinking: true))
        #expect(grid.theme?.palette.count == 256)
        #expect(grid.theme?.background == CmuxGrid.RGB(0x16, 0x16, 0x16))
        let warn = try #require(grid.rowSpans.first { $0.text == "xxxx" })
        #expect(warn.style.foreground == .palette(3))
        #expect(warn.style.background == .default)
        let prompt = try #require(grid.rowSpans.first { $0.row == 6 && $0.column == 54 })
        #expect(prompt.style.flags == .bold)
        if case .rgb = prompt.style.foreground {} else { Issue.record("expected an RGB foreground") }
    }

    @Test("style ids are not part of what a grid says")
    func renumberedStylesDecodeEqual() throws {
        let url = try CmuxGridFixture.data("cmux-grid-shell.json")
        var results = try #require(JSONSerialization.jsonObject(with: url) as? [[String: Any]])
        let original = try #require(results.first { $0["render_grid"] != nil })
        var shifted = original
        var grid = try #require(shifted["render_grid"] as? [String: Any])
        grid["styles"] = (grid["styles"] as? [[String: Any]])?.map { style -> [String: Any] in
            var renumbered = style
            renumbered["id"] = (style["id"] as? Int ?? 0) + 100
            return renumbered
        }
        grid["row_spans"] = (grid["row_spans"] as? [[String: Any]])?.map { span -> [String: Any] in
            var renumbered = span
            renumbered["style_id"] = (span["style_id"] as? Int ?? 0) + 100
            return renumbered
        }
        shifted["render_grid"] = grid
        results = [original, shifted]
        let decoded = try JSONDecoder().decode([CmuxReplayResult].self, from: JSONSerialization.data(withJSONObject: results))
        #expect(decoded[0].renderGrid != nil)
        #expect(decoded[0] == decoded[1])
    }

    @Test("a frame without style sources reads its colors as literal RGB")
    func legacyStyleIsRGB() throws {
        let grid = try frame("styles")
        let legacy = try #require(grid.rowSpans.first { $0.text == "legacyhex" })
        #expect(legacy.style.foreground == .rgb(.init(0x33, 0xAA, 0x55)))
    }

    // MARK: Row 3: a replay without a render_grid

    @Test("a replay without a grid decodes to none")
    func gridlessReplay() throws {
        let data = try CmuxGridFixture.data("cmux-grid-shell.json")
        let results = try JSONDecoder().decode([CmuxReplayResult].self, from: data)
        #expect(results.first?.renderGrid == nil)
        #expect(results.dropFirst().allSatisfy { $0.renderGrid != nil })
    }

    @Test("a grid of an unknown format decodes to none")
    func unknownFormat() throws {
        let json = Data(#"{"render_grid":{"format":"cmux.render-grid.v9","columns":3,"rows":1,"row_spans":[]}}"#.utf8)
        #expect(try JSONDecoder().decode(CmuxReplayResult.self, from: json).renderGrid == nil)
    }

    @Test("no grid keeps the last paint: no bytes, no clear, and the next grid is a comparison")
    func missingGridKeepsLastPaint() throws {
        let grid = try frame("primary-with-history")
        var encoder = CmuxGridEncoder()
        let model = terminal(for: grid)
        let before = encoder.encode(nil)
        #expect(before.kind == .skipped)
        #expect(before.bytes.isEmpty)
        paint(grid, with: &encoder, on: model)
        let gap = paint(try frame("primary-with-history"), with: &encoder, on: model)
        #expect(gap.kind == .unchanged)
        let missing = encoder.encode(nil)
        #expect(missing.kind == .skipped)
        #expect(missing.bytes.isEmpty)
        let again = paint(grid, with: &encoder, on: model)
        #expect(again.kind == .unchanged)
        #expect(again.bytes.isEmpty)
        expectScreen(model, shows: grid, historyCount: grid.scrollbackRows)
        #expect(model.fullResets == 1)
    }

    @Test("a frame marked as a delta is not painted")
    func deltaFrameSkipped() throws {
        var grid = try frame("styles")
        grid.isFull = false
        var encoder = CmuxGridEncoder()
        let result = encoder.encode(grid)
        #expect(result.kind == .skipped)
        #expect(result.bytes.isEmpty)
    }

    // MARK: Row 8: wide, combining and emoji cells

    @Test("wide, combining and emoji cells land in the grid's columns")
    func wideCells() throws {
        let grid = try frame("wide")
        var encoder = CmuxGridEncoder()
        let model = terminal(for: grid)
        paint(grid, with: &encoder, on: model)
        expectScreen(model, shows: grid)
        let screen = model.screen
        #expect(screen[0][0].text == "中" && screen[0][0].width == 2 && screen[0][1].isSpacer)
        #expect(screen[0][4].text == "字" && screen[0][5].isSpacer)
        #expect(screen[0][6].visibleText == "")
        #expect(screen[0][7].text == "a" && screen[0][8].text == "b")
        #expect(screen[2][0].text == "e\u{301}" && screen[2][1].text == "a\u{308}" && screen[2][3].text == "n\u{303}")
        #expect(screen[3][0].text == "😀" && screen[3][2].text == "x" && screen[3][4].text == "👨‍👩‍👧")
        #expect(screen[4][0].text == "❤️" && screen[4][3].text == "🇺🇸")
        #expect(screen[5][16].text == "中" && screen[5][22].text == "符" && screen[5][24].text == "x")
        #expect(screen[6][38].text == "中" && screen[6][39].isSpacer)
    }

    @Test("a span after wide characters stays at its own column")
    func columnAfterWide() throws {
        let grid = CmuxGrid(
            columns: 20, rows: 2,
            rowSpans: [
                .init(row: 0, column: 0, text: "中文👨‍👩‍👧é", cellWidth: 7),
                .init(row: 0, column: 9, text: "end", cellWidth: 3),
            ])
        var encoder = CmuxGridEncoder()
        let model = terminal(for: grid)
        paint(grid, with: &encoder, on: model)
        expectScreen(model, shows: grid)
        #expect(model.screen[0][9].text == "e")
    }

    @Test("a span the grid sizes differently from the text is still painted at its column")
    func disagreeingWidth() throws {
        let grid = CmuxGrid(
            columns: 20, rows: 1,
            rowSpans: [
                .init(row: 0, column: 2, text: "中a", cellWidth: 9),
                .init(row: 0, column: 12, text: "z", cellWidth: 1),
            ])
        var encoder = CmuxGridEncoder()
        let model = terminal(for: grid)
        paint(grid, with: &encoder, on: model)
        #expect(model.screen[0][2].text == "中")
        #expect(model.screen[0][12].text == "z")
    }

    @Test("a wide character at the last column does not wrap the row")
    func wideAtEdge() throws {
        let grid = CmuxGrid(
            columns: 8, rows: 3,
            rowSpans: [.init(row: 0, column: 6, text: "中", cellWidth: 2), .init(row: 1, column: 0, text: "next", cellWidth: 4)])
        var encoder = CmuxGridEncoder()
        let model = terminal(for: grid)
        paint(grid, with: &encoder, on: model)
        expectScreen(model, shows: grid)
    }

    // MARK: Row 9: the alternate screen

    @Test("entering and leaving the alternate screen repaints and keeps scrollback once")
    func alternateRoundTrip() throws {
        var encoder = CmuxGridEncoder()
        let primary = try frame("primary-with-history")
        let model = terminal(for: primary)
        #expect(paint(primary, with: &encoder, on: model).kind == .full)
        #expect(model.history.count == 5)

        let tui = try frame("alternate-no-history")
        #expect(paint(tui, with: &encoder, on: model).kind == .full)
        #expect(model.isAlternate)
        expectScreen(model, shows: tui)

        let back = try frame("primary-again")
        #expect(paint(back, with: &encoder, on: model).kind == .full)
        #expect(!model.isAlternate)
        expectScreen(model, shows: back, historyCount: 5)
    }

    @Test("an alternate frame that carries the scrollback flows it behind the screen once")
    func alternateWithHistory() throws {
        var encoder = CmuxGridEncoder()
        let tui = try frame("alternate-with-history")
        let model = terminal(for: tui)
        paint(tui, with: &encoder, on: model)
        #expect(model.isAlternate)
        expectScreen(model, shows: tui, historyCount: 5)

        let back = try frame("primary-again")
        paint(back, with: &encoder, on: model)
        expectScreen(model, shows: back, historyCount: 5)
    }

    @Test("new scrollback lines are appended to history, not repainted")
    func scrollbackAppend() throws {
        var encoder = CmuxGridEncoder()
        let first = try frame("primary-with-history")
        let model = terminal(for: first)
        paint(first, with: &encoder, on: model)
        let next = try frame("primary-scrolled-two")
        let result = paint(next, with: &encoder, on: model)
        #expect(result.kind == .diff)
        #expect(!result.bytes.starts(with: Data([0x1B, 0x63])))
        expectScreen(model, shows: next, historyCount: 7)
        #expect(model.fullResets == 1)
    }

    @Test("scrollback the Mac dropped from the top still lines up, and history grows by the new lines only")
    func scrollbackEviction() throws {
        var encoder = CmuxGridEncoder()
        let first = try frame("primary-with-history")
        let model = terminal(for: first)
        paint(first, with: &encoder, on: model)
        var next = try frame("primary-scrolled-two")
        next.scrollbackSpans = next.scrollbackSpans.filter { $0.row >= 2 }.map { span in
            var shifted = span
            shifted.row -= 2
            return shifted
        }
        next.scrollbackRows -= 2
        let result = paint(next, with: &encoder, on: model)
        #expect(result.kind == .diff)
        expectScreen(model, shows: next, historyCount: 7)
    }

    @Test("an ordinary scroll sends line feeds and the new rows, not the rows that moved")
    func ordinaryScroll() throws {
        func row(_ index: Int, _ text: String) -> CmuxGrid.Span {
            .init(row: index, column: 0, text: text, cellWidth: text.count)
        }
        let before = CmuxGrid(
            columns: 20, rows: 6, rowSpans: (0..<6).map { row($0, "row \($0)") })
        var after = CmuxGrid(
            columns: 20, rows: 6, rowSpans: (0..<6).map { row($0, "row \($0 + 2)") },
            scrollbackSpans: [row(0, "row 0"), row(1, "row 1")], scrollbackRows: 2)
        after.cursor = .init(row: 5, column: 5)
        var encoder = CmuxGridEncoder()
        let model = terminal(for: before)
        paint(before, with: &encoder, on: model)
        let result = paint(after, with: &encoder, on: model)
        let text = String(decoding: result.bytes, as: UTF8.self)
        #expect(result.kind == .diff)
        #expect(result.bytes.count < 140)
        #expect(text.contains("row 6") && text.contains("row 7"))
        #expect(!text.contains("row 0") && !text.contains("row 1") && !text.contains("row 3") && !text.contains("row 4"))
        expectScreen(model, shows: after, historyCount: 2)
    }

    @Test("grapheme clustering is set before any text is painted")
    func clusteringBeforeText() throws {
        let grid = CmuxGrid(
            columns: 10, rows: 2, modes: [.init(code: 2027, on: false), .init(code: 2004, on: true)],
            rowSpans: [.init(row: 0, column: 0, text: "abc", cellWidth: 3)])
        var encoder = CmuxGridEncoder()
        let text = String(decoding: encoder.encode(grid).bytes, as: UTF8.self)
        let mode = try #require(text.range(of: "\(escape)[?2027l"))
        let cells = try #require(text.range(of: "abc"))
        #expect(mode.lowerBound < cells.lowerBound)
        #expect(text.components(separatedBy: "\(escape)[?2027l").count == 2)
    }

    // MARK: Mouse modes, colors and repeated history

    private func mouseGrid(event: Int?, format: Int?) -> CmuxGrid {
        let events = [9, 1000, 1002, 1003].map { CmuxGrid.Mode(code: $0, on: $0 == event) }
        let formats = [1005, 1006, 1015, 1016].map { CmuxGrid.Mode(code: $0, on: $0 == format) }
        return CmuxGrid(
            columns: 10, rows: 2, modes: events + formats, rowSpans: [.init(row: 0, column: 0, text: "m", cellWidth: 1)])
    }

    @Test("a full paint leaves the grid's mouse event and format selected")
    func mouseSelectorsOnFullPaint() {
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(mouseGrid(event: 1000, format: 1006), with: &encoder, on: model)
        #expect(model.mouseEvent == 1000)
        #expect(model.mouseFormat == 1006)
        expectScreen(model, shows: mouseGrid(event: 1000, format: 1006))
    }

    @Test("a diff moves the mouse selectors and can clear them")
    func mouseSelectorsOnDiff() {
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(mouseGrid(event: 1000, format: 1006), with: &encoder, on: model)
        paint(mouseGrid(event: 1002, format: 1006), with: &encoder, on: model)
        #expect(model.mouseEvent == 1002)
        #expect(model.mouseFormat == 1006)
        paint(mouseGrid(event: 1002, format: 1015), with: &encoder, on: model)
        #expect(model.mouseEvent == 1002)
        #expect(model.mouseFormat == 1015)
        paint(mouseGrid(event: nil, format: nil), with: &encoder, on: model)
        #expect(model.mouseEvent == nil)
        #expect(model.mouseFormat == nil)
    }

    private func themed(_ theme: CmuxGrid.Theme?) -> CmuxGrid {
        CmuxGrid(columns: 10, rows: 2, theme: theme)
    }

    private func palette(count: Int, changing index: Int? = nil) -> [CmuxGrid.RGB] {
        (0..<count).map { $0 == index ? .init(9, 9, 9) : $0 < 16 ? .init(UInt8($0), 0, 0) : CmuxGridGenerator.standardPalette($0) }
    }

    @Test("a color the Mac stops setting goes back to the terminal's own, one channel at a time")
    func colorChannelsReset() {
        let red = CmuxGrid.RGB(200, 0, 0)
        let blue = CmuxGrid.RGB(0, 0, 200)
        let full = CmuxGrid.Theme(foreground: red, background: blue, cursor: red, palette: palette(count: 256))
        let steps: [(String, CmuxGrid.Theme?)] = [
            ("cursor reset", .init(foreground: red, background: blue, cursor: nil, palette: palette(count: 256))),
            ("cursor back", full),
            ("foreground reset", .init(foreground: nil, background: blue, cursor: red, palette: palette(count: 256))),
            ("background reset", .init(foreground: nil, background: nil, cursor: red, palette: palette(count: 256))),
            ("palette shrinks", .init(foreground: nil, background: nil, cursor: nil, palette: palette(count: 16))),
            ("palette grows with an override", .init(foreground: red, background: nil, cursor: nil, palette: palette(count: 256, changing: 40))),
            ("theme gone", nil),
        ]
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(themed(full), with: &encoder, on: model)
        for (name, theme) in steps {
            paint(themed(theme), with: &encoder, on: model)
            #expect(model.foreground == theme?.foreground, "\(name): foreground")
            #expect(model.background == theme?.background, "\(name): background")
            #expect(model.cursorColor == theme?.cursor, "\(name): cursor color")
            if theme == nil || theme?.palette.count == 16 {
                #expect(model.paletteColor(40) == CmuxGridGenerator.standardPalette(40), "\(name): palette 40")
            }
        }
    }

    @Test("repeated lines still grow history by the lines the producer pushed")
    func repeatedHistory() {
        func line(_ text: String) -> [CmuxGrid.Span] { [.init(row: 0, column: 0, text: text, cellWidth: text.count)] }
        func grid(_ history: [String], total: UInt64, space: UInt64 = 1) -> CmuxGrid {
            CmuxGrid(
                columns: 10, rows: 2, scrollbackSpans: history.enumerated().flatMap { index, text in
                    line(text).map { var placed = $0; placed.row = index; return placed }
                }, scrollbackRows: history.count, historyRows: total, rowSpaceRevision: space)
        }
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(grid(["A", "A"], total: 10), with: &encoder, on: model)
        #expect(model.history.count == 2)
        let first = paint(grid(["A", "A"], total: 11), with: &encoder, on: model)
        #expect(first.kind == .diff)
        #expect(model.history.count == 3)
        paint(grid(["A", "A"], total: 13), with: &encoder, on: model)
        #expect(model.history.count == 5)
        paint(grid(["A", ""], total: 14), with: &encoder, on: model)
        #expect(model.history.count == 6)
        paint(grid(["", ""], total: 15), with: &encoder, on: model)
        #expect(model.history.count == 7)
        paint(grid(["", ""], total: 16), with: &encoder, on: model)
        #expect(model.history.count == 8)
        let same = paint(grid(["", ""], total: 16), with: &encoder, on: model)
        #expect(same.kind == .unchanged)
        #expect(model.history.count == 8)
    }

    @Test("history whose rows moved is painted again, not matched by content")
    func movedRowsRepaint() {
        func grid(_ history: [String], total: UInt64, space: UInt64) -> CmuxGrid {
            CmuxGrid(
                columns: 10, rows: 2, scrollbackSpans: history.enumerated().map { index, text in
                    .init(row: index, column: 0, text: text, cellWidth: text.count)
                }, scrollbackRows: history.count, historyRows: total, rowSpaceRevision: space)
        }
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(grid(["a", "b"], total: 2, space: 1), with: &encoder, on: model)
        let moved = paint(grid(["b", "c"], total: 3, space: 2), with: &encoder, on: model)
        #expect(moved.kind == .full)
        #expect(model.history.count == 2)
        expectScreen(model, shows: grid(["b", "c"], total: 3, space: 2))
    }

    // MARK: What a paint contains

    @Test("a full paint resets the terminal first")
    func fullPaintResets() throws {
        var encoder = CmuxGridEncoder()
        let result = encoder.encode(try frame("styles"))
        #expect(result.kind == .full)
        #expect(result.bytes.starts(with: Data([0x1B, 0x63])))
    }

    @Test("an unchanged grid paints nothing, however its revision moved")
    func unchanged() throws {
        var encoder = CmuxGridEncoder()
        let grid = try frame("styles")
        encoder.encode(grid)
        let result = encoder.encode(grid)
        #expect(result.kind == .unchanged)
        #expect(result.bytes.isEmpty)
    }

    @Test("one changed row repaints that row alone")
    func oneRow() throws {
        var encoder = CmuxGridEncoder()
        var grid = try #require(try CmuxGridFixture.grids("cmux-grid-shell.json").first)
        let model = terminal(for: grid)
        paint(grid, with: &encoder, on: model)
        let row = try #require(grid.rowSpans.first { $0.text == "xxxx" }?.row)
        grid.rowSpans = grid.rowSpans.map { span in
            var changed = span
            if span.row == row, span.text == "xxxx" { changed.text = "yyyy" }
            return changed
        }
        let result = paint(grid, with: &encoder, on: model)
        #expect(result.kind == .diff)
        #expect(result.bytes.count < 300)
        #expect(String(decoding: result.bytes, as: UTF8.self).components(separatedBy: "\(escape)[2K").count == 2)
        expectScreen(model, shows: grid)
    }

    @Test("a cursor move alone paints no rows")
    func cursorOnly() throws {
        var encoder = CmuxGridEncoder()
        var grid = try frame("styles")
        let model = terminal(for: grid)
        paint(grid, with: &encoder, on: model)
        grid.cursor = .init(row: 3, column: 5, visible: true, shape: .bar, blinking: false)
        let result = paint(grid, with: &encoder, on: model)
        #expect(result.kind == .diff)
        #expect(!String(decoding: result.bytes, as: UTF8.self).contains("\(escape)[2K"))
        expectScreen(model, shows: grid)
    }

    @Test("a theme change sends colors and repaints no rows")
    func themeOnly() throws {
        var encoder = CmuxGridEncoder()
        var grid = try #require(try CmuxGridFixture.grids("cmux-grid-shell.json").first)
        let model = terminal(for: grid)
        paint(grid, with: &encoder, on: model)
        grid.theme?.palette[5] = .init(1, 2, 3)
        grid.theme?.background = .init(9, 9, 9)
        let result = paint(grid, with: &encoder, on: model)
        let text = String(decoding: result.bytes, as: UTF8.self)
        #expect(result.kind == .diff)
        #expect(text.contains("\(escape)]4;5;rgb:01/02/03"))
        #expect(!text.contains("\(escape)[2K"))
        expectScreen(model, shows: grid)
    }

    @Test("the terminal's own theme is left alone when asked")
    func themeNotApplied() throws {
        var encoder = CmuxGridEncoder(applyTheme: false)
        let grid = try #require(try CmuxGridFixture.grids("cmux-grid-shell.json").first)
        let text = String(decoding: encoder.encode(grid).bytes, as: UTF8.self)
        #expect(!text.contains("\(escape)]4;"))
        #expect(!text.contains("\(escape)]11;"))
    }

    @Test("a different size is a full paint")
    func resize() throws {
        var encoder = CmuxGridEncoder()
        let grids = try CmuxGridFixture.grids("cmux-grid-shell.json")
        let model = terminal(for: grids[0])
        paint(grids[0], with: &encoder, on: model)
        let last = try #require(grids.last)
        #expect(last.columns == 50)
        let result = paint(last, with: &encoder, on: model)
        #expect(result.kind == .full)
        expectScreen(model, shows: last)
    }

    @Test("forgetting what was painted makes the next grid a full paint")
    func forget() throws {
        var encoder = CmuxGridEncoder()
        let grid = try frame("styles")
        encoder.encode(grid)
        encoder.forget()
        #expect(encoder.encode(grid).kind == .full)
    }

    @Test("the model notices a screen that is not the grid's")
    func modelCatchesWrongScreen() throws {
        var encoder = CmuxGridEncoder()
        let model = terminal(for: try frame("styles"))
        paint(try frame("styles"), with: &encoder, on: model)
        #expect(!model.differences(from: CmuxVTExpectation(try frame("wide"))).isEmpty)
    }

    // MARK: Speed

    /// Every row full: five styled spans of 40 columns, and wide text on some rows.
    private func denseGrid(columns: Int, rows: Int) -> CmuxGrid {
        var spans: [CmuxGrid.Span] = []
        for row in 0..<rows {
            for block in 0..<(columns / 40) {
                let wide = row % 7 == 0 && block == 2
                let text = wide ? String(repeating: "中文", count: 10) : String(repeating: "abcdefgh", count: 5)
                let style = CmuxGridGenerator.styles[(row + block) % CmuxGridGenerator.styles.count]
                spans.append(.init(row: row, column: block * 40, text: text, cellWidth: 40, style: style))
            }
        }
        return CmuxGrid(
            columns: columns, rows: rows, cursor: .init(row: 3, column: 7), rowSpans: spans,
            scrollbackSpans: (0..<200).map { .init(row: $0, column: 0, text: "history line \($0)", cellWidth: 14 + String($0).count) },
            scrollbackRows: 200)
    }

    @Test("a dense 200 by 60 grid encodes in under 2 ms in a release build")
    func encodeTime() throws {
        let grid = denseGrid(columns: 200, rows: 60)
        var changed = grid
        changed.rowSpans = changed.rowSpans.map { span in
            var edited = span
            if span.row % 12 == 0, span.column == 0 { edited.text = String(repeating: "q", count: span.text.count) }
            return edited
        }
        let clock = ContinuousClock()
        let iterations = 100
        var full = Duration.zero
        var diff = Duration.zero
        var fullBytes = 0
        for _ in 0..<iterations {
            var encoder = CmuxGridEncoder()
            full += clock.measure { fullBytes = encoder.encode(grid).bytes.count }
            diff += clock.measure { _ = encoder.encode(changed) }
        }
        let fullMilliseconds = Double(full.components.attoseconds) / 1e15 / Double(iterations)
            + Double(full.components.seconds) * 1000 / Double(iterations)
        let diffMilliseconds = Double(diff.components.attoseconds) / 1e15 / Double(iterations)
            + Double(diff.components.seconds) * 1000 / Double(iterations)
        print("cmux grid encode 200x60: full \(fullMilliseconds) ms (\(fullBytes) bytes), 5 rows changed \(diffMilliseconds) ms")
        #if DEBUG
            #expect(fullMilliseconds < 40)
        #else
            #expect(fullMilliseconds < 2)
        #endif
    }
}

/// The keyboard changes a primary screen's rows, and the reader's place in the
/// scrollback has to outlive it, so no paint may reset the terminal.
@Suite("cmux grid encoder across a change of rows")
struct CmuxGridRowChangeTests {
    private static let older = ["h1", "h2"]

    private func grid(
        _ screen: [String], history: [String] = older, total: UInt64 = 2, kind: CmuxGrid.Screen = .primary
    ) -> CmuxGrid {
        func spans(_ lines: [String]) -> [CmuxGrid.Span] {
            lines.enumerated().map { .init(row: $0, column: 0, text: $1, cellWidth: $1.count) }
        }
        return CmuxGrid(
            columns: 10, rows: screen.count, activeScreen: kind,
            cursor: .init(row: screen.count - 1, column: 0), rowSpans: spans(screen),
            scrollbackSpans: spans(history), scrollbackRows: history.count, historyRows: total,
            rowSpaceRevision: 1)
    }

    /// The terminal and the encoder painting it, `rows` tall.
    private struct Phone {
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 4)

        mutating func paint(_ grid: CmuxGrid, rows: Int) -> CmuxGridEncoder.Paint.Kind {
            if model.rows != rows { model.resizeRows(rows) }
            let paint = encoder.encode(grid, local: .init(columns: 10, rows: rows))
            model.feed(paint.bytes)
            return paint.kind
        }

        var history: [String] { model.history.map { $0.map(\.visibleText).joined() } }
        var screen: [String] { model.screen.map { $0.map(\.visibleText).joined() } }
    }

    @Test("a pane that follows the phone's rows pushes each line into scrollback once")
    func paneFollows() {
        var phone = Phone()
        let tall = grid(["a", "b", "c", "d"])
        let short = grid(["c", "d"], history: ["h1", "h2", "a", "b"], total: 4)
        #expect(phone.paint(tall, rows: 4) == .full)
        #expect(phone.paint(tall, rows: 2) == .diff)
        #expect(phone.screen == ["c", "d"])
        #expect(phone.paint(short, rows: 2) != .full)
        #expect(phone.history == ["h1", "h2", "a", "b"])
        #expect(phone.paint(short, rows: 4) == .diff)
        #expect(phone.paint(tall, rows: 4) == .diff)
        #expect(phone.screen == ["a", "b", "c", "d"])
        #expect(phone.history == ["h1", "h2"])
    }

    @Test("both changes in one frame keep the scrollback too")
    func inOneFrame() {
        var phone = Phone()
        let tall = grid(["a", "b", "c", "d"])
        let short = grid(["c", "d"], history: ["h1", "h2", "a", "b"], total: 4)
        _ = phone.paint(tall, rows: 4)
        #expect(phone.paint(short, rows: 2) == .diff)
        #expect(phone.history == ["h1", "h2", "a", "b"])
        #expect(phone.paint(tall, rows: 4) == .diff)
        #expect(phone.screen == ["a", "b", "c", "d"])
        #expect(phone.history == ["h1", "h2"])
    }

    @Test("a pane that keeps its rows pushes nothing the phone already moved up")
    func paneKeepsItsRows() {
        var phone = Phone()
        _ = phone.paint(grid(["a", "b", "c", "d"]), rows: 4)
        _ = phone.paint(grid(["a", "b", "c", "d"]), rows: 2)
        #expect(phone.history == ["h1", "h2", "a", "b"])
        let written = grid(["b", "c", "d", "e"], history: ["h1", "h2", "a"], total: 3)
        #expect(phone.paint(written, rows: 2) == .diff)
        #expect(phone.screen == ["d", "e"])
        #expect(phone.history == ["h1", "h2", "a", "b"])
        // Growing again takes the pane's own newest line onto the screen too.
        #expect(phone.paint(written, rows: 4) == .diff)
        #expect(phone.screen == ["b", "c", "d", "e"])
        #expect(phone.history == ["h1", "h2", "a"])
    }

    @Test("a pane that stays shorter gets back what the phone pulled up with its next output")
    func paneStaysShorter() {
        var phone = Phone()
        _ = phone.paint(grid(["a", "b", "c", "d"]), rows: 4)
        let short = grid(["c", "d"], history: ["h1", "h2", "a", "b"], total: 4)
        _ = phone.paint(short, rows: 2)
        _ = phone.paint(short, rows: 4)
        let written = grid(["d", "e"], history: ["h1", "h2", "a", "b", "c"], total: 5)
        #expect(phone.paint(written, rows: 4) == .diff)
        #expect(phone.screen == ["d", "e", "", ""])
        #expect(phone.history == ["h1", "h2", "a", "b", "c"])
        // The pane takes lines back that the phone has again, so no patch can.
        #expect(phone.paint(grid(["b", "c", "d", "e"], history: ["h1", "h2", "a"], total: 3), rows: 4) == .full)
        #expect(phone.screen == ["b", "c", "d", "e"])
        #expect(phone.history == ["h1", "h2", "a"])
    }

    enum Rewrite: CaseIterable {
        case history, columns, alternate, clearedLater
    }

    @Test("anything but a change of rows over the same scrollback is painted again", arguments: Rewrite.allCases)
    func paintedAgain(rewrite: Rewrite) {
        var phone = Phone()
        let tall = grid(["a", "b", "c", "d"])
        _ = phone.paint(tall, rows: 4)
        let kind: CmuxGridEncoder.Paint.Kind
        switch rewrite {
        case .history:
            kind = phone.paint(grid(["c", "d"], history: ["x"], total: 1), rows: 2)
        case .columns:
            kind = phone.encoder.encode(tall, local: .init(columns: 8, rows: 2)).kind
        case .alternate:
            kind = phone.paint(grid(["c", "d"], kind: .alternate), rows: 2)
        case .clearedLater:
            _ = phone.paint(tall, rows: 2)
            kind = phone.paint(grid(["a", "b", "c", "d"], history: [], total: 0), rows: 2)
        }
        #expect(kind == .full)
    }
}
