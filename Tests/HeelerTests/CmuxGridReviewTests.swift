import Foundation
import Testing

@testable import Heeler

/// Claims from the Gemini review of 2bd09758a, each written as the failing
/// case it describes.
@Suite("cmux grid review claims")
struct CmuxGridReviewTests {
    private let escape = "\u{1B}"

    @discardableResult
    private func paint(
        _ grid: CmuxGrid, with encoder: inout CmuxGridEncoder, on model: CmuxVTModel, local: CmuxGrid.Size? = nil
    ) -> CmuxGridEncoder.Paint {
        let size = local ?? CmuxGrid.Size(columns: grid.columns, rows: grid.rows)
        if model.columns != size.columns || model.rows != size.rows { model.resize(columns: size.columns, rows: size.rows) }
        let result = encoder.encode(grid, local: local)
        model.feed(result.bytes)
        return result
    }

    private func history(_ lines: [String], total: UInt64?, space: UInt64? = 1) -> CmuxGrid {
        CmuxGrid(
            columns: 10, rows: 2,
            scrollbackSpans: lines.enumerated().compactMap { index, text in
                text.isEmpty ? nil : .init(row: index, column: 0, text: text, cellWidth: text.count)
            }, scrollbackRows: lines.count, historyRows: total, rowSpaceRevision: space)
    }

    // MARK: 1. History after the producer cleared it

    @Test("history the Mac cleared is not kept because one blank line matches its end")
    func clearedHistory() {
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(history(["A", "B", ""], total: 3, space: 1), with: &encoder, on: model)
        let result = paint(history([""], total: 1, space: 2), with: &encoder, on: model)
        #expect(result.kind == .full)
        #expect(model.history.count == 1)
    }

    @Test("history that changed with no line pushed is repainted, not extended")
    func changedWithoutPush() {
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(history(["A", "B"], total: 5), with: &encoder, on: model)
        let result = paint(history(["B", "C"], total: 5), with: &encoder, on: model)
        #expect(result.kind == .full)
        #expect(model.history.count == 2)
    }

    @Test("without the producer's count, history that shrank is repainted")
    func shrunkWithoutCounters() {
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(history(["A", "", ""], total: nil, space: nil), with: &encoder, on: model)
        let result = paint(history([""], total: nil, space: nil), with: &encoder, on: model)
        #expect(result.kind == .full)
        #expect(model.history.count == 1)
    }

    // MARK: 2. Modes the Mac stopped listing

    private func modes(_ list: [CmuxGrid.Mode]) -> CmuxGrid {
        CmuxGrid(columns: 10, rows: 2, modes: list, rowSpans: [.init(row: 0, column: 0, text: "m", cellWidth: 1)])
    }

    @Test("modes a later frame leaves out go back to their defaults")
    func omittedModes() {
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(
            modes([.init(code: 1000, on: true), .init(code: 1006, on: true), .init(code: 2004, on: true), .init(code: 2027, on: false)]),
            with: &encoder, on: model)
        #expect(model.mouseEvent == 1000 && model.mode(2004) && !model.mode(2027))
        paint(modes([]), with: &encoder, on: model)
        #expect(model.mouseEvent == nil)
        #expect(model.mouseFormat == nil)
        #expect(!model.mode(2004))
        #expect(model.mode(2027))
    }

    @Test("a mouse mode left out of a group leaves the member that stays")
    func omittedGroupMember() {
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 2)
        paint(modes([.init(code: 1000, on: true), .init(code: 1002, on: true)]), with: &encoder, on: model)
        paint(modes([.init(code: 1000, on: true)]), with: &encoder, on: model)
        #expect(model.mouseEvent == 1000)
    }

    // MARK: 3. Widths

    @Test("a skin-tone modifier leaves a text-default base at one column, and VS15 makes an emoji narrow")
    func modifierAndTextPresentationWidths() {
        // Read back from Ghostty in the live test: the modifier does not widen the base.
        for cluster in ["✌🏻", "☝🏻", "✍🏻", "🖐🏻", "🏋🏻", "🕵🏻"] as [Character] {
            #expect(CmuxCellWidth.of(cluster) == 1, "\(cluster)")
        }
        #expect(CmuxCellWidth.of("👍🏽") == 2)
        #expect(CmuxCellWidth.of("⚡\u{FE0E}") == 1)
    }

    @Test("a run whose declared width the text disagrees with is not clipped by guesswork")
    func clipsOnlyWhatItCanMeasure() {
        let grid = CmuxGrid(
            columns: 12, rows: 1, rowSpans: [.init(row: 0, column: 0, text: "👨‍👩‍👧", cellWidth: 6)])
        var encoder = CmuxGridEncoder()
        let bytes = encoder.encode(grid, local: .init(columns: 4, rows: 1)).bytes
        #expect(bytes.range(of: Data("👨".utf8)) == nil)
    }

    @Test("a zero-width character after a cluster does not move the cursor")
    func zeroWidthStaysPut() {
        let grid = CmuxGrid(
            columns: 12, rows: 1,
            rowSpans: [.init(row: 0, column: 5, text: "é\u{200B}x", cellWidth: 2)])
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 12, rows: 1)
        let result = paint(grid, with: &encoder, on: model)
        #expect(model.screen[0][5].text.hasPrefix("é"))
        #expect(model.screen[0][6].text == "x")
        #expect(result.bytes.range(of: Data("é\u{200B}".utf8)) != nil)
    }

    @Test("ASCII text longer than its declared width does not spill over the next span")
    func asciiLongerThanWidth() {
        let grid = CmuxGrid(
            columns: 10, rows: 1,
            rowSpans: [.init(row: 0, column: 0, text: "hello", cellWidth: 2), .init(row: 0, column: 2, text: "X", cellWidth: 1)])
        var encoder = CmuxGridEncoder()
        let model = CmuxVTModel(columns: 10, rows: 1)
        paint(grid, with: &encoder, on: model)
        #expect(model.screen[0].prefix(5).map(\.visibleText) == ["h", "e", "X", "", ""])
    }

    // MARK: 4. Turning the theme on and off

    private func themed(_ foreground: CmuxGrid.RGB) -> CmuxGrid {
        CmuxGrid(
            columns: 10, rows: 1, theme: .init(foreground: foreground, background: nil, cursor: nil, palette: []))
    }

    @Test("switching the theme on later applies it, and off later removes it")
    func applyThemeToggles() {
        let red = CmuxGrid.RGB(200, 0, 0)
        var encoder = CmuxGridEncoder(applyTheme: false)
        let model = CmuxVTModel(columns: 10, rows: 1)
        paint(themed(red), with: &encoder, on: model)
        #expect(model.foreground == nil)
        encoder.applyTheme = true
        paint(themed(red), with: &encoder, on: model)
        #expect(model.foreground == red)
        encoder.applyTheme = false
        paint(themed(red), with: &encoder, on: model)
        #expect(model.foreground == nil)
    }
}
