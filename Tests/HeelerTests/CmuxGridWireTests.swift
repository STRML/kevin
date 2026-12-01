import Foundation
import Testing

@testable import Heeler

/// What the wire says, cell by cell, with the expectations written out here and
/// not derived from the decoder; and what a frame from another program may and
/// may not do to the app.
@Suite("cmux grid wire")
struct CmuxGridWireTests {
    private func json(
        columns: Int = 10, rows: Int = 2, extra: [String: Any] = [:], styles: [[String: Any]] = [],
        spans: [[String: Any]] = []
    ) throws -> Data {
        var grid: [String: Any] = [
            "format": "cmux.render-grid.v1", "columns": columns, "rows": rows, "styles": styles, "row_spans": spans,
        ]
        grid.merge(extra) { _, new in new }
        return try JSONSerialization.data(withJSONObject: ["render_grid": grid])
    }

    private func decode(_ data: Data) throws -> CmuxGrid? {
        try JSONDecoder().decode(CmuxReplayResult.self, from: data).renderGrid
    }

    // MARK: Styles

    @Test("each style attribute on the wire is that attribute in the terminal's cell")
    func attributeMapping() throws {
        let attributes: [(key: String, flag: CmuxGrid.Style.Flags)] = [
            ("bold", .bold), ("faint", .faint), ("italic", .italic), ("underline", .underline), ("blink", .blink),
            ("inverse", .inverse), ("invisible", .invisible), ("strikethrough", .strikethrough),
            ("overline", .overline),
        ]
        for attribute in attributes {
            let data = try json(
                styles: [["id": 0], ["id": 7, attribute.key: true]],
                spans: [["row": 0, "column": 0, "text": "x", "cell_width": 1, "style_id": 7]])
            let grid = try #require(try decode(data))
            var encoder = CmuxGridEncoder()
            let model = CmuxVTModel(columns: 10, rows: 2)
            model.feed(encoder.encode(grid).bytes)
            #expect(model.screen[0][0].style == CmuxGrid.Style(flags: attribute.flag), "\(attribute.key)")
            #expect(model.screen[0][1].style == .default)
        }
    }

    @Test("wire colors are default, palette or RGB in the terminal's cell")
    func colorMapping() throws {
        let styles: [[String: Any]] = [
            ["id": 0],
            ["id": 1, "foreground": "#08BDBA", "foreground_source": "palette", "foreground_palette_index": 3,
                "background": "#161616", "background_source": "default"],
            ["id": 2, "foreground": "#F38BA8", "foreground_source": "rgb", "background": "#112233",
                "background_source": "palette", "background_palette_index": 200],
            ["id": 3, "foreground": "#F2F4F8", "foreground_source": "default", "background": "#010203",
                "background_source": "rgb"],
            ["id": 4, "foreground": "#33AA55"],
        ]
        let spans: [[String: Any]] = (1...4).map {
            ["row": 0, "column": $0 - 1, "text": "x", "cell_width": 1, "style_id": $0]
        }
        let grid = try #require(try decode(json(styles: styles, spans: spans)))
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        model.feed(encoder.encode(grid).bytes)
        let cells = model.screen[0].prefix(4).map(\.style)
        #expect(cells[0] == CmuxGrid.Style(foreground: .palette(3), background: .default))
        #expect(cells[1] == CmuxGrid.Style(foreground: .rgb(.init(0xF3, 0x8B, 0xA8)), background: .palette(200)))
        #expect(cells[2] == CmuxGrid.Style(foreground: .default, background: .rgb(.init(1, 2, 3))))
        #expect(cells[3] == CmuxGrid.Style(foreground: .rgb(.init(0x33, 0xAA, 0x55)), background: .default))
    }

    // MARK: Frames the app refuses

    @Test("frames past the limits are malformed, so no grid and the last paint stays")
    func limits() throws {
        #expect(try decode(json(columns: 2001)) == nil)
        #expect(try decode(json(rows: 1001)) == nil)
        #expect(try decode(json(columns: 0)) == nil)
        #expect(try decode(json(extra: ["scrollback_rows": 1_000_000_000])) == nil)
        let palette = (0..<300).map { _ in "#000000" }
        #expect(try decode(json(extra: ["terminal_theme": ["palette": palette]])) == nil)
        #expect(try decode(json(extra: ["format": "other"])) == nil)
        #expect(try decode(json()) != nil)
    }

    @Test("hostile numbers in a painted frame cannot trap the app")
    func hostileFields() throws {
        let hostile = CmuxGrid(
            columns: 10, rows: 3,
            cursor: .init(row: Int.min, column: Int.max),
            modes: [
                .init(code: Int.max, on: true), .init(code: -5, on: true), .init(code: 70_000, ansi: true, on: false),
                .init(code: 2004, on: true),
            ],
            rowSpans: [
                .init(row: 0, column: 4, text: "wide", cellWidth: Int.max),
                .init(row: 0, column: Int.max, text: "far", cellWidth: 3),
                .init(row: Int.min, column: 0, text: "above", cellWidth: 5),
                .init(row: 1, column: -3, text: "left", cellWidth: 4),
                .init(row: 1, column: 0, text: "neg", cellWidth: Int.min),
                .init(row: 2, column: 0, text: "ok", cellWidth: 2),
            ],
            scrollbackRows: 0, theme: .init(foreground: nil, background: nil, cursor: nil, palette: []),
            historyRows: UInt64.max, rowSpaceRevision: UInt64.max)
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 3)
        model.feed(encoder.encode(hostile).bytes)
        #expect(model.screen[2][0].text == "o")
        #expect(model.mode(2004))
    }

    @Test("an oversize frame is skipped and the paint before it stands")
    func oversizeKeepsLastPaint() throws {
        let good = CmuxGrid(columns: 10, rows: 2, rowSpans: [.init(row: 0, column: 0, text: "hi", cellWidth: 2)])
        var encoder = CmuxGridEncoder()
        encoder.encode(good)
        let huge = CmuxGrid(columns: 1_000_000_000, rows: 1_000_000_000)
        #expect(encoder.encode(huge).kind == .skipped)
        let history = CmuxGrid(columns: 10, rows: 2, scrollbackRows: Int.max)
        #expect(encoder.encode(history).kind == .skipped)
        #expect(encoder.encode(good).kind == .unchanged)
    }
}
