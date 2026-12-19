import Foundation
import Testing

@testable import Heeler

/// Claude Code's box as a cmux screen: what the locator names as an editor, and where it refuses.
/// The caret is a reversed cell, as the detector reads it (`FieldText.read`).
@Suite("cmux editor locator")
struct CmuxEditorLocatorTests {
    private static let columns = 60
    private static let rule = String(repeating: "─", count: columns)
    private static let reverse = CmuxGrid.Style(flags: [.inverse])
    private static let dim = CmuxGrid.Style(flags: [.faint])

    /// The box between its rules on rows 3 to 5, with the mode line under it. `input` holds the
    /// spans of row 4, each with its column.
    private func grid(
        input: [CmuxGrid.Span], extraInputRow: [CmuxGrid.Span] = [], below: [CmuxGrid.Span] = [],
        glyph: String = "❯", cursor: CmuxGrid.Cursor? = nil
    ) -> CmuxGrid {
        var spans = [
            CmuxGrid.Span(row: 0, column: 0, text: "⏺ Done.", style: .default),
            CmuxGrid.Span(row: 3, column: 0, text: Self.rule, style: .default),
            CmuxGrid.Span(row: 4, column: 0, text: glyph + "\u{00A0}", style: .default),
        ]
        spans += input
        spans += extraInputRow
        let bottom = extraInputRow.isEmpty ? 5 : 6
        spans.append(CmuxGrid.Span(row: bottom, column: 0, text: Self.rule, style: .default))
        spans += below
        spans.append(CmuxGrid.Span(row: bottom + 2, column: 2, text: "⏸ manual mode on", style: Self.dim))
        return CmuxGrid(
            surfaceID: "s", columns: Self.columns, rows: 10, cursor: cursor, rowSpans: spans, anchor: "screen")
    }

    private func span(_ text: String, at column: Int, row: Int = 4, style: CmuxGrid.Style = .default) -> CmuxGrid.Span {
        CmuxGrid.Span(row: row, column: column, text: text, style: style)
    }

    @Test("an empty box: the caret is its blank reversed cell, at the first editable column")
    func emptyBox() throws {
        let editor = try #require(CmuxEditorLocator.claude(grid(input: [span(" ", at: 2, style: Self.reverse)])))
        #expect(editor.row == 4)
        #expect(editor.start == 2)
        #expect(editor.end == 2)
        #expect(editor.caret == 2)
        #expect(editor.isEmpty)
        #expect(editor.caretIsInverseCell)
        #expect(editor.opens == ["/", "@", "!"])
    }

    @Test("typed text with the caret after it: the draft ends where the text does, and the caret cell is cleared with it")
    func draftWithCaretAtTheEnd() throws {
        let editor = try #require(CmuxEditorLocator.claude(
            grid(input: [span("fix the tests", at: 2), span(" ", at: 15, style: Self.reverse)])))
        #expect(editor.end == 15)
        #expect(editor.caret == 15)
        #expect(editor.clearEnd == 16)
        #expect(!editor.isEmpty)
    }

    @Test("a caret inside the text sits on the character it reverses, and that character is part of the draft")
    func caretInTheMiddle() throws {
        let editor = try #require(CmuxEditorLocator.claude(
            grid(input: [span("fix ", at: 2), span("t", at: 6, style: Self.reverse), span("he tests", at: 7)])))
        #expect(editor.end == 15)
        #expect(editor.caret == 6)
        #expect(editor.clearEnd == 15)
    }

    @Test("a placeholder is an empty box whose first character is the caret, and the guess blanks it")
    func placeholderBox() throws {
        let editor = try #require(CmuxEditorLocator.claude(
            grid(input: [span("T", at: 2, style: Self.reverse), span("ry \"fix lint errors\"", at: 3, style: Self.dim)])))
        #expect(editor.isEmpty)
        #expect(editor.caret == 2)
        #expect(editor.end == 2 + "Try \"fix lint errors\"".count)
    }

    @Test("a box with no caret on screen is not an editor")
    func noCaret() {
        #expect(CmuxEditorLocator.claude(grid(input: [span("fix", at: 2)])) == nil)
    }

    @Test("a hardware cursor on the input row stands in when no cell is reversed")
    func hardwareCursor() throws {
        let editor = try #require(CmuxEditorLocator.claude(
            grid(input: [span("fix", at: 2)], cursor: .init(row: 4, column: 5))))
        #expect(editor.caret == 5)
        #expect(!editor.caretIsInverseCell)
    }

    @Test("a draft that wraps to a second row is not an editor")
    func wrappedDraft() {
        let wrapped = grid(
            input: [span("a long first line", at: 2)],
            extraInputRow: [span("second line", at: 2, row: 5), span(" ", at: 13, row: 5, style: Self.reverse)])
        #expect(CmuxEditorLocator.claude(wrapped) == nil)
    }

    @Test("shell mode is not an editor")
    func shellMode() {
        #expect(CmuxEditorLocator.claude(grid(input: [span(" ", at: 2, style: Self.reverse)], glyph: "!")) == nil)
    }

    @Test("a command list drawn under the box is not an editor")
    func commandListUnderTheBox() {
        let popup = grid(
            input: [span(" ", at: 2, style: Self.reverse)],
            below: [span("/help        Show help and commands", at: 2, row: 6)])
        #expect(CmuxEditorLocator.claude(popup) == nil)
    }

    @Test("a screen with no box is not an editor")
    func noBox() {
        let plain = CmuxGrid(
            surfaceID: "s", columns: Self.columns, rows: 10,
            rowSpans: [CmuxGrid.Span(row: 0, column: 0, text: "$ ls", style: .default)], anchor: "screen")
        #expect(CmuxEditorLocator.claude(plain) == nil)
    }

    @Test("two reversed cells in the input row are not one caret")
    func twoCarets() {
        #expect(CmuxEditorLocator.claude(
            grid(input: [span("a", at: 2, style: Self.reverse), span("b", at: 3, style: Self.reverse)])) == nil)
    }

    @Test("the engine guesses in the box the locator names, and the guess lands where the caret is")
    func engineInTheClaudeBox() throws {
        let empty = grid(input: [span(" ", at: 2, style: Self.reverse)])
        var engine = PredictionEngine(locate: CmuxEditorLocator.claude)
        let start = ContinuousClock.now
        engine.receive(empty, sequence: 1, at: start)
        engine.accept([.character("h"), .character("i")], at: start + .milliseconds(5))
        let drawn = engine.render(on: empty)
        let row = drawn.rowSpans.filter { $0.row == 4 && $0.column >= 2 }.sorted { $0.column < $1.column }
        #expect(row.map(\.text).joined() == "hi ")
        #expect(row.first { $0.style.flags.contains(.underline) }?.text == "hi")
        #expect(row.first { $0.style.flags.contains(.inverse) }?.column == 4)
        let echoed = grid(input: [span("hi", at: 2), span(" ", at: 4, style: Self.reverse)])
        engine.fenced(2, .sent(afterSeq: 1), at: start + .milliseconds(10))
        engine.receive(echoed, sequence: 2, at: start + .milliseconds(60))
        #expect(engine.guesses.isEmpty)
    }

    // MARK: - Antigravity CLI (agy)

    private static let agyRuleStyle = CmuxGrid.Style(foreground: .palette(8))
    private static let agyPromptStyle = CmuxGrid.Style(foreground: .palette(12))

    private func agyGrid(
        input: [CmuxGrid.Span] = [],
        extraInputRow: [CmuxGrid.Span] = [],
        below: [CmuxGrid.Span] = [],
        glyph: String = ">",
        bottomRuleText: String? = nil,
        cursor: CmuxGrid.Cursor? = .init(row: 4, column: 2, visible: true)
    ) -> CmuxGrid {
        let promptStyle = glyph == "!"
            ? CmuxGrid.Style(foreground: .palette(4), flags: [.bold])
            : Self.agyPromptStyle
        var spans = [
            CmuxGrid.Span(row: 0, column: 0, text: "Done.", style: .default),
            CmuxGrid.Span(row: 3, column: 0, text: Self.rule, style: Self.agyRuleStyle),
            CmuxGrid.Span(row: 4, column: 0, text: glyph + " ", style: promptStyle),
        ]
        spans += input
        spans += extraInputRow
        let bottom = extraInputRow.isEmpty ? 5 : 6
        spans.append(CmuxGrid.Span(
            row: bottom, column: 0, text: bottomRuleText ?? Self.rule, style: Self.agyRuleStyle))
        spans += below
        if below.isEmpty {
            spans.append(CmuxGrid.Span(row: bottom + 1, column: 0, text: "? for shortcuts", style: Self.dim))
        }
        return CmuxGrid(
            surfaceID: "s", columns: Self.columns, rows: 10, cursor: cursor, rowSpans: spans, anchor: "screen")
    }

    @Test("locator(for:) returns locators for Claude Code and Antigravity CLI")
    func locatorForProgramSupportsClaudeAndAgy() {
        #expect(CmuxEditorLocator.locator(for: .claude) != nil)
        #expect(CmuxEditorLocator.locator(for: .agy) != nil)
        #expect(CmuxEditorLocator.locator(for: .codex) == nil)
    }

    @Test("an empty agy box locates at column 2 using the hardware cursor")
    func agyEmptyBoxWithHardwareCursor() throws {
        let editor = try #require(CmuxEditorLocator.agy(agyGrid()))
        #expect(editor.row == 4)
        #expect(editor.start == 2)
        #expect(editor.end == 2)
        #expect(editor.caret == 2)
        #expect(editor.isEmpty)
        #expect(!editor.caretIsInverseCell)
        #expect(editor.opens == ["/", "@", "!"])
    }

    @Test("agy typed text with hardware cursor at the end")
    func agyDraftWithHardwareCursorAtEnd() throws {
        let editor = try #require(CmuxEditorLocator.agy(
            agyGrid(input: [span("fix the tests", at: 2)], cursor: .init(row: 4, column: 15, visible: true))))
        #expect(editor.end == 15)
        #expect(editor.caret == 15)
        #expect(editor.clearEnd == 15)
        #expect(!editor.isEmpty)
        #expect(!editor.caretIsInverseCell)
    }

    @Test("agy bottom rule with embedded context badge still locates via hardware cursor")
    func agyEmbeddedContextIndicatorBottomRule() throws {
        let badge = " ctx 42% "
        let left = String(repeating: "─", count: Self.columns - badge.count - 2)
        let embeddedRule = left + badge + "──"
        let editor = try #require(CmuxEditorLocator.agy(
            agyGrid(input: [span("hello", at: 2)], bottomRuleText: embeddedRule,
                    cursor: .init(row: 4, column: 7, visible: true))))
        #expect(editor.row == 4)
        #expect(editor.start == 2)
        #expect(editor.end == 7)
        #expect(editor.caret == 7)
        #expect(!editor.isEmpty)
    }

    @Test("agy refuses bash mode, wrapped drafts, overlays, and hidden cursors")
    func agyRefusesBashModeWrappedDraftAndOverlay() {
        #expect(CmuxEditorLocator.agy(agyGrid(glyph: "!")) == nil)
        let wrapped = agyGrid(
            input: [span("first line", at: 2)],
            extraInputRow: [span("second line", at: 2, row: 5)],
            cursor: .init(row: 5, column: 13, visible: true))
        #expect(CmuxEditorLocator.agy(wrapped) == nil)
        let popup = agyGrid(
            input: [span("/help", at: 2)],
            below: [span("> /help   Show help", at: 0, row: 6)],
            cursor: .init(row: 4, column: 7, visible: true))
        #expect(CmuxEditorLocator.agy(popup) == nil)
        #expect(CmuxEditorLocator.agy(agyGrid(cursor: .init(row: 4, column: 2, visible: false))) == nil)
    }

    @Test("PredictionEngine predicts underlined text and advances the hardware cursor in an agy box")
    func engineInTheAgyBox() throws {
        let empty = agyGrid()
        var engine = PredictionEngine(locate: CmuxEditorLocator.agy)
        let start = ContinuousClock.now
        engine.receive(empty, sequence: 1, at: start)
        engine.accept([.character("h"), .character("i")], at: start + .milliseconds(5))
        let drawn = engine.render(on: empty)
        let row = drawn.rowSpans.filter { $0.row == 4 && $0.column >= 2 }.sorted { $0.column < $1.column }
        #expect(row.map(\.text).joined() == "hi")
        #expect(row.first { $0.style.flags.contains(.underline) }?.text == "hi")
        #expect(drawn.cursor?.row == 4 && drawn.cursor?.column == 4)
        let echoed = agyGrid(input: [span("hi", at: 2)], cursor: .init(row: 4, column: 4, visible: true))
        engine.fenced(2, .sent(afterSeq: 1), at: start + .milliseconds(10))
        engine.receive(echoed, sequence: 2, at: start + .milliseconds(60))
        #expect(engine.guesses.isEmpty)
    }

    // MARK: agy 1.6 bottom rule with an embedded `ctx 42%` badge

    private static let tokyoNight = CmuxGrid.Style(foreground: .rgb(.init(0x7a, 0xa2, 0xf7)))

    private func agyContextGrid(
        input: [CmuxGrid.Span] = [], below: [CmuxGrid.Span] = [], cursorColumn: Int = 2
    ) -> CmuxGrid {
        let badge = " ctx 42% "
        let embeddedRule = String(repeating: "─", count: Self.columns - badge.count - 2) + badge + "──"
        return agyGrid(
            input: input, below: below, bottomRuleText: embeddedRule,
            cursor: .init(row: 4, column: cursorColumn, visible: true))
    }

    @Test("under an embedded ctx badge, the ordinary footer still locates the empty box")
    func agyContextBadgeWithFooter() throws {
        let editor = try #require(CmuxEditorLocator.agy(agyContextGrid(
            below: [span("? for shortcuts", at: 0, row: 6, style: Self.dim)])))
        #expect(editor.isEmpty)
        #expect(editor.caret == 2)
    }

    @Test(
        "under an embedded ctx badge, what takes the next key from the draft is not an editor",
        arguments: [
            "> /help   Show help", "› selected", "No matches", "Tasks", "Switch Model",
            "Action required (1 of 2)", "> ● [03:08:03] sleep 40 running",
            "-- INSERT --", "-- VISUAL --", "activated code search mode", "activated bash mode",
            "press ctrl+b again to send command to background",
        ])
    func agyContextBadgeRefusesWhatTakesKeys(_ footer: String) {
        let grid = agyContextGrid(
            input: [span("hi", at: 2)], below: [span(footer, at: 0, row: 6)], cursorColumn: 4)
        #expect(CmuxEditorLocator.agy(grid) == nil)
    }

    @Test(
        "a mode's hint in a color of its own is an empty box, without dim, whole or cut at the edge",
        arguments: [AgyScreen.modeHints[2], String(AgyScreen.modeHints[1].prefix(55)) + "..."])
    func agyColoredModeHintIsAPlaceholder(_ hint: String) throws {
        let grid = agyContextGrid(input: [span(hint, at: 2, style: Self.tokyoNight)])
        let editor = try #require(CmuxEditorLocator.agy(grid))
        #expect(editor.isEmpty)
    }

    @Test("other text in a color of its own is a typed draft")
    func agyColoredDraftIsTyped() throws {
        let grid = agyContextGrid(input: [span("fix the tests", at: 2, style: Self.tokyoNight)], cursorColumn: 15)
        let editor = try #require(CmuxEditorLocator.agy(grid))
        #expect(!editor.isEmpty)
    }

    // MARK: Program switches

    private final class Pane {
        var program: ChatProgram? = .agy
        var repaints = 0
    }

    @MainActor
    private func prediction(_ pane: Pane, at clock: ContinuousClock.Instant) -> CmuxPrediction {
        CmuxPrediction(
            locate: CmuxEditorLocator.agy, now: { clock }, isReadable: { true }, program: { pane.program },
            heardAt: { clock }, staleAfter: .seconds(60), repaint: { pane.repaints += 1 })
    }

    @MainActor
    private func pause(_ prediction: CmuxPrediction, on grid: CmuxGrid) {
        for sequence in 1...PredictionEngine.killsToPause {
            prediction.received(grid, sequence: sequence)
            prediction.accept(Data("a".utf8), guessing: true)
            prediction.fenced(1, reply: .failure(CancellationError()))
        }
    }

    @MainActor @Test("agy, then no program, then agy again keeps the pause three kills began")
    func transientProgramLossKeepsThePause() {
        let pane = Pane()
        let prediction = prediction(pane, at: .now)
        let box = agyGrid()
        pause(prediction, on: box)
        pane.program = nil
        prediction.received(box, sequence: 10)
        pane.program = .agy
        prediction.received(box, sequence: 11)
        prediction.accept(Data("b".utf8), guessing: true)
        #expect(!prediction.hasDrawnGuess)
    }

    @MainActor @Test("a switch to another program the locator reads starts guessing over")
    func switchToAnotherProgramResetsThePause() {
        let pane = Pane()
        let prediction = prediction(pane, at: .now)
        pause(prediction, on: agyGrid())
        pane.program = .claude
        prediction.received(grid(input: [span(" ", at: 2, style: Self.reverse)]), sequence: 10)
        prediction.accept(Data("b".utf8), guessing: true)
        #expect(prediction.hasDrawnGuess)
    }

    @MainActor @Test("a key after the pane leaves agy repaints away the guess it drew")
    func leavingAgyRepaintsTheDrawnGuess() {
        let pane = Pane()
        let prediction = prediction(pane, at: .now)
        prediction.received(agyGrid(), sequence: 1)
        prediction.accept(Data("a".utf8), guessing: true)
        #expect(prediction.hasDrawnGuess)
        let before = pane.repaints
        pane.program = .codex
        prediction.accept(Data("b".utf8), guessing: true)
        #expect(!prediction.hasDrawnGuess)
        #expect(pane.repaints == before + 1)
    }
}
