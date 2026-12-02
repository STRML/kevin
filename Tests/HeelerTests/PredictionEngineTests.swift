import Foundation
import Testing

@testable import Heeler

/// The failure matrix of the predicted echo, at the engine: what a key draws, what confirms a
/// guess, what kills it, and that no guess outlives the screen that closes its editor. The grids
/// are small and made by hand; the Claude Code box is read in `CmuxEditorLocatorTests`.
@Suite("predicted echo engine")
struct PredictionEngineTests {
    private let t0 = ContinuousClock.now
    private func at(_ milliseconds: Int) -> ContinuousClock.Instant { t0 + .milliseconds(milliseconds) }

    /// A prompt `❯ ` at column 0 of row 3, then the draft; the cursor sits after it unless told.
    private func screen(
        _ text: String = "", caret: Int? = nil, placeholder: Bool = false, columns: Int = 40,
        showsEditor: Bool = true, surface: String = "s", inverseCaret: Bool = false
    ) -> CmuxGrid {
        var spans = [CmuxGrid.Span(row: 0, column: 0, text: "agent output", style: .default)]
        if showsEditor { spans.append(CmuxGrid.Span(row: 3, column: 0, text: "❯ ", style: .default)) }
        if !text.isEmpty {
            let style = CmuxGrid.Style(flags: placeholder ? [.faint] : [])
            spans.append(CmuxGrid.Span(row: 3, column: 2, text: text, style: style))
        }
        let column = caret ?? 2 + text.count
        if inverseCaret {
            let inverse = CmuxGrid.Style(flags: [.inverse])
            spans.append(CmuxGrid.Span(row: 3, column: column, text: " ", style: inverse))
        }
        return CmuxGrid(
            surfaceID: surface, columns: columns, rows: 6, cursor: .init(row: showsEditor && !inverseCaret ? 3 : 5, column: column),
            rowSpans: spans, anchor: "screen")
    }

    private let locator: PredictionEngine.Locator = { grid in
        guard let prompt = grid.rowSpans.first(where: { $0.column == 0 && $0.text == "❯ " }) else { return nil }
        let rest = grid.rowSpans.filter { $0.row == prompt.row && $0.column >= 2 && $0.style.flags != [.inverse] }
        let end = rest.map { $0.column + $0.text.count }.max() ?? 2
        let inverse = grid.rowSpans.first { $0.row == prompt.row && $0.column >= 2 && $0.style.flags == [.inverse] }
        let caret = inverse?.column ?? grid.cursor.flatMap { $0.row == prompt.row ? $0.column : nil }
        guard let caret, caret >= 2 else { return nil }
        return PredictionEditor(
            row: prompt.row, start: 2, end: end, clearEnd: inverse.map { max(end, $0.column + 1) } ?? end,
            caret: caret, isEmpty: rest.first.map { $0.style.flags.contains(.faint) } ?? true,
            caretIsInverseCell: inverse != nil, opens: ["/", "@", "!"])
    }

    private func started(showing grid: CmuxGrid? = nil, sequence: Int = 1) -> PredictionEngine {
        var engine = PredictionEngine(locate: locator)
        engine.receive(grid ?? screen(), sequence: sequence, at: at(0))
        return engine
    }

    private func keys(_ text: String) -> [PredictedKey] { text.map { .character($0) } }

    /// The row of the editor, as text from its first editable column.
    private func draft(_ grid: CmuxGrid) -> String {
        let spans = grid.rowSpans.filter { $0.row == 3 && $0.column >= 2 }.sorted { $0.column < $1.column }
        var text = ""
        for span in spans {
            text += String(repeating: " ", count: max(span.column - 2 - text.count, 0)) + span.text
        }
        while text.last == " " { text.removeLast() }
        return text
    }

    private func underlined(_ grid: CmuxGrid) -> String {
        grid.rowSpans.filter { $0.row == 3 && $0.style.flags.contains(.underline) }
            .sorted { $0.column < $1.column }.map(\.text).joined()
    }

    private func cursorColumn(_ grid: CmuxGrid) -> Int? { grid.cursor?.column }

    // MARK: Draw and confirm (F1, F3, F7, F25, F26, F28, F34)

    @Test("an empty box draws each printable at once, underlined, with the cursor after the last")
    func drawsPrintables() {
        var engine = started()
        let changed = engine.accept(keys("abc"), at: at(10))
        #expect(changed)
        let drawn = engine.render(on: screen())
        #expect(draft(drawn) == "abc")
        #expect(underlined(drawn) == "abc")
        #expect(cursorColumn(drawn) == 5)
        #expect(engine.hasDrawnGuess)
    }

    @Test("an echo after the write confirms the guess, and the true grid paints the same text without underline")
    func echoConfirms() {
        var engine = started()
        engine.accept(keys("abc"), at: at(10))
        engine.fenced(3, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("abc"), sequence: 2, at: at(60))
        #expect(engine.guesses.isEmpty)
        #expect(!engine.hasDrawnGuess)
        let truth = screen("abc")
        #expect(engine.render(on: truth) == truth)
    }

    @Test("the first character of a nonempty draft is still guessed once an earlier one has echoed (F34)")
    func guessesGoOnAfterTheBoxHoldsADraft() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("a"), sequence: 2, at: at(50))
        engine.accept(keys("bc"), at: at(60))
        let drawn = engine.render(on: screen("a"))
        #expect(draft(drawn) == "abc")
        #expect(underlined(drawn) == "bc")
    }

    @Test("a screen that shows part of the keys confirms them and keeps drawing the rest")
    func partialEcho() {
        var engine = started()
        engine.accept(keys("abc"), at: at(10))
        engine.fenced(3, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("a"), sequence: 2, at: at(50))
        #expect(engine.guesses.count == 2)
        let drawn = engine.render(on: screen("a"))
        #expect(draft(drawn) == "abc")
        #expect(underlined(drawn) == "bc")
        #expect(cursorColumn(drawn) == 5)
    }

    @Test("a screen with the text and the caret still behind waits, and the timer decides (F3)")
    func lateEchoWaits() {
        var engine = started()
        engine.accept(keys("ab"), at: at(10))
        engine.fenced(2, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen(), sequence: 2, at: at(40))
        #expect(engine.guesses.count == 2)
        engine.receive(screen("ab", caret: 2), sequence: 3, at: at(80))
        #expect(engine.guesses.count == 2)
        engine.tick(at: at(300))
        #expect(engine.guesses.count == 2)
        engine.tick(at: at(520))
        #expect(engine.guesses.isEmpty)
        #expect(engine.render(on: screen()) == screen())
    }

    @Test("one screen with two accepted characters and the caret after both confirms both (F25)")
    func twoAtOnce() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.accept(keys("b"), at: at(30))
        engine.fenced(1, .sent(afterSeq: 1), at: at(15))
        engine.fenced(1, .sent(afterSeq: 1), at: at(35))
        engine.receive(screen("ab"), sequence: 2, at: at(70))
        #expect(engine.guesses.isEmpty)
    }

    @Test("a screen number that skips ahead still confirms (F7, F28)")
    func gapsAreTolerated() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("a"), sequence: 9, at: at(60))
        #expect(engine.guesses.isEmpty)
    }

    @Test("a screen numbered at or below the fence cannot confirm")
    func theFenceIsAnExclusionBound() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .sent(afterSeq: 3), at: at(20))
        engine.receive(screen("a"), sequence: 3, at: at(30))
        #expect(engine.guesses.count == 1)
        engine.receive(screen("a"), sequence: 4, at: at(40))
        #expect(engine.guesses.isEmpty)
    }

    @Test("a screen that arrives before the reply naming the fence is judged when the reply comes (F26)")
    func earlyScreenIsKept() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.receive(screen("a"), sequence: 2, at: at(40))
        #expect(engine.guesses.count == 1)
        engine.fenced(1, .sent(afterSeq: 1), at: at(50))
        #expect(engine.guesses.isEmpty)
    }

    @Test("a repaint that changes nothing in the line is not a contradiction (F27)")
    func unrelatedPaintIsIgnored() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .sent(afterSeq: 1), at: at(20))
        var spinner = screen()
        spinner.rowSpans.append(CmuxGrid.Span(row: 1, column: 0, text: "thinking ⠹", style: .default))
        engine.receive(spinner, sequence: 2, at: at(40))
        #expect(engine.guesses.count == 1)
    }

    @Test("a box that moved to another row still confirms where the newest screen finds it")
    func theBoxMoves() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .sent(afterSeq: 1), at: at(20))
        var moved = screen("a")
        moved.rowSpans = moved.rowSpans.map { span in
            var span = span
            if span.row == 3 { span.row = 4 }
            return span
        }
        moved.cursor = .init(row: 4, column: 3)
        engine.receive(moved, sequence: 2, at: at(40))
        #expect(engine.guesses.isEmpty)
    }

    // MARK: Kill (F4, F5, F17, F18, F29, F30, F31)

    @Test("a screen that shows other text where the guess went ends it, and the epoch after draws nothing")
    func contradictionKills() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("x"), sequence: 2, at: at(40))
        #expect(engine.guesses.isEmpty)
        engine.accept(keys("b"), at: at(50))
        #expect(!engine.hasDrawnGuess)
        #expect(engine.render(on: screen("x")) == screen("x"))
    }

    @Test("a guess drawn in a tentative epoch is confirmed by its echo, and then the next key draws at once")
    func confirmationEndsTheTentativeEpoch() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("x"), sequence: 2, at: at(40))
        engine.accept(keys("b"), at: at(50))
        engine.fenced(1, .sent(afterSeq: 2), at: at(55))
        engine.receive(screen("xb"), sequence: 3, at: at(90))
        engine.accept(keys("c"), at: at(100))
        #expect(draft(engine.render(on: screen("xb"))) == "xbc")
    }

    @Test("a screen with no editor ends every guess in the same paint, and none comes back (F29, F30)")
    func closingFrameKillsAll() {
        var engine = started()
        engine.accept(keys("abc"), at: at(10))
        engine.fenced(3, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("a"), sequence: 2, at: at(50))
        let dialog = screen(showsEditor: false)
        engine.receive(dialog, sequence: 3, at: at(80))
        #expect(engine.guesses.isEmpty)
        #expect(engine.render(on: dialog) == dialog)
        engine.accept(keys("password"), at: at(90))
        #expect(!engine.hasDrawnGuess)
        engine.receive(screen("a"), sequence: 4, at: at(120))
        engine.accept(keys("q"), at: at(130))
        #expect(!engine.hasDrawnGuess, "the epoch after a kill draws nothing until an echo confirms")
    }

    @Test("an already confirmed epoch gives no guess to a key typed after the closing frame")
    func confirmedEpochThenNoEditor() {
        var engine = started()
        for (index, character) in "abc".enumerated() {
            engine.accept([.character(character)], at: at(10 + index * 40))
            engine.fenced(1, .sent(afterSeq: index + 1), at: at(15 + index * 40))
            engine.receive(screen(String("abc".prefix(index + 1))), sequence: index + 2, at: at(40 + index * 40))
        }
        #expect(engine.guesses.isEmpty)
        let masked = screen(showsEditor: false)
        engine.receive(masked, sequence: 9, at: at(300))
        engine.accept(keys("s"), at: at(310))
        #expect(engine.render(on: masked) == masked)
        #expect(!engine.hasDrawnGuess)
    }

    @Test("with the closing frame never shown, the window's guesses expire on the local timer and none re-arms")
    func omittedClosingFrame() {
        var engine = started()
        for (index, character) in "ab".enumerated() {
            engine.accept([.character(character)], at: at(10 + index * 40))
            engine.fenced(1, .sent(afterSeq: index + 1), at: at(15 + index * 40))
            engine.receive(screen(String("ab".prefix(index + 1))), sequence: index + 2, at: at(40 + index * 40))
        }
        engine.accept(keys("s"), at: at(200))
        #expect(engine.hasDrawnGuess)
        engine.tick(at: at(710))
        #expect(!engine.hasDrawnGuess)
        engine.accept(keys("e"), at: at(720))
        #expect(!engine.hasDrawnGuess)
        engine.tick(at: at(5000))
        #expect(engine.render(on: screen("ab")) == screen("ab"))
    }

    @Test("a reply that says queued ends the guess at once")
    func queuedKills() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .queued, at: at(20))
        #expect(engine.guesses.isEmpty)
    }

    @Test("a write that failed ends the guess and counts")
    func failedKills() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .failed, at: at(20))
        #expect(engine.guesses.isEmpty)
    }

    @Test("a reply with no number from a script that named the fence turns guessing off (F31)")
    func unfencedReplyDisables() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.fenced(1, .unfenced, at: at(20))
        #expect(engine.guesses.isEmpty)
        #expect(!engine.isEnabled)
        engine.accept(keys("b"), at: at(30))
        #expect(!engine.hasDrawnGuess)
    }

    @Test("three kills in thirty seconds pause guessing until Return (F18)")
    func killStreak() {
        var engine = started()
        for round in 0..<3 {
            engine.accept(keys("a"), at: at(round * 1000))
            engine.fenced(1, .failed, at: at(round * 1000 + 5))
        }
        #expect(engine.isPaused)
        engine.accept(keys("b"), at: at(4000))
        #expect(engine.guesses.isEmpty)
        engine.accept([.submit], at: at(4100))
        #expect(!engine.isPaused)
    }

    @Test("a guess a later Tab or Escape outdated is not counted against the streak when it times out")
    func outdatedGuessesDoNotCount() {
        var engine = started()
        for round in 0..<3 {
            let base = round * 1000
            engine.accept(keys("hi"), at: at(base))
            engine.accept([.other], at: at(base + 10))
            engine.tick(at: at(base + 700))
        }
        #expect(!engine.isPaused)
    }

    @Test("Return takes the guesses away at once, with the line it ends, and does not count")
    func returnClearsTheGuesses() {
        var engine = started()
        engine.accept(keys("hi"), at: at(10))
        #expect(engine.hasDrawnGuess)
        engine.accept([.submit], at: at(20))
        #expect(engine.guesses.isEmpty)
        #expect(engine.render(on: screen()) == screen())
        #expect(!engine.isPaused)
    }

    // MARK: What is drawn (F6, F15, F21, F35, F37)

    @Test("the first Backspace in an epoch stays hidden until a guess is confirmed, then later ones draw at once (F37)")
    func firstBackspaceWaits() {
        var engine = started(showing: screen("hello"))
        engine.accept([.backspace], at: at(10))
        #expect(!engine.hasDrawnGuess)
        #expect(engine.render(on: screen("hello")) == screen("hello"))
        engine.fenced(1, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("hell"), sequence: 2, at: at(50))
        engine.accept([.backspace], at: at(60))
        #expect(draft(engine.render(on: screen("hell"))) == "hel")
        #expect(cursorColumn(engine.render(on: screen("hell"))) == 5)
    }

    @Test("Left and Right move the cursor without touching the text, and clamp at both ends (F21)")
    func caretMoves() {
        var engine = started(showing: screen("abc"))
        engine.accept([.left], at: at(10))
        let moved = engine.render(on: screen("abc"))
        #expect(cursorColumn(moved) == 4)
        #expect(draft(moved) == "abc")
        #expect(underlined(moved) == "")
        engine.accept([.right, .right], at: at(20))
        #expect(cursorColumn(engine.render(on: screen("abc"))) == 5)
        var edge = started(showing: screen("ab", caret: 2))
        edge.accept([.left, .backspace], at: at(10))
        #expect(edge.guesses.isEmpty)
    }

    @Test("a character typed mid-line shifts the text to its right (F35)")
    func midLineInsert() {
        var engine = started(showing: screen("abcd", caret: 4))
        engine.accept(keys("X"), at: at(10))
        let drawn = engine.render(on: screen("abcd", caret: 4))
        #expect(draft(drawn) == "abXcd")
        #expect(underlined(drawn) == "X")
        #expect(cursorColumn(drawn) == 5)
    }

    @Test("the first guess blanks a placeholder, and the guess takes its neighbour's colors, never dim")
    func placeholderIsBlanked() {
        var engine = started(showing: screen("Try something", caret: 2, placeholder: true))
        engine.accept(keys("a"), at: at(10))
        let drawn = engine.render(on: screen("Try something", caret: 2, placeholder: true))
        #expect(draft(drawn) == "a")
        #expect(drawn.rowSpans.filter { $0.row == 3 && $0.column >= 2 }.allSatisfy { !$0.style.flags.contains(.faint) })
    }

    @Test("a guessed space is not underlined, and a guessed letter keeps the foreground beside it")
    func glyphStyle() {
        var grid = screen("ab")
        grid.rowSpans = grid.rowSpans.map { span in
            var span = span
            if span.row == 3, span.column == 2 { span.style = .init(foreground: .palette(4)) }
            return span
        }
        var engine = started(showing: grid)
        engine.accept([.character(" "), .character("c")], at: at(10))
        let drawn = engine.render(on: grid)
        #expect(draft(drawn) == "ab c")
        #expect(underlined(drawn) == "c")
        let guessed = drawn.rowSpans.first { $0.text == "c" }
        #expect(guessed?.style.foreground == .palette(4))
    }

    @Test("a key that opens a mode in an empty box begins a tentative epoch (F35)")
    func modeOpenerIsTentative() {
        var engine = started()
        engine.accept(keys("/"), at: at(10))
        #expect(!engine.hasDrawnGuess)
        engine.fenced(1, .sent(afterSeq: 1), at: at(15))
        engine.receive(screen("/"), sequence: 2, at: at(40))
        engine.accept(keys("h"), at: at(50))
        #expect(draft(engine.render(on: screen("/"))) == "/h")
    }

    @Test("Tab, Escape and other keys end the run: what follows draws nothing until it is confirmed (F6)")
    func otherKeysEndTheRun() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.accept([.other], at: at(20))
        engine.accept(keys("b"), at: at(30))
        #expect(draft(engine.render(on: screen())) == "a")
    }

    @Test("a caret the program draws as an inverse cell moves with the guess (F16)")
    func inverseCaret() {
        let grid = screen("ab", inverseCaret: true)
        var engine = started(showing: grid)
        engine.accept(keys("c"), at: at(10))
        let drawn = engine.render(on: grid)
        #expect(draft(drawn) == "abc")
        let inverse = drawn.rowSpans.filter { $0.row == 3 && $0.style.flags.contains(.inverse) }
        #expect(inverse.map(\.column) == [5])
    }

    // MARK: Gate (F5, F12, F13)

    @Test("nothing is guessed where mouse tracking is on, the program holds the alternate screen, the rows are scrolled back, or no editor shows (F5)")
    func gateRefuses() {
        var tracked = screen()
        tracked.modes = [.init(code: 1000, on: true)]
        var back = screen()
        back.anchor = "scrollback"
        var fullScreen = screen()
        fullScreen.activeScreen = .alternate
        for grid in [tracked, back, fullScreen, screen(showsEditor: false)] {
            var engine = started(showing: grid)
            let changed = engine.accept(keys("a"), at: at(10))
            #expect(!changed)
            #expect(engine.guesses.isEmpty)
        }
    }

    @Test("a character that would reach the last column is not guessed (F12)")
    func rightEdge() {
        var engine = started(showing: screen("abcdefg", columns: 10))
        engine.accept(keys("h"), at: at(10))
        #expect(engine.guesses.isEmpty)
        engine.accept(keys("i"), at: at(20))
        #expect(engine.guesses.isEmpty)
    }

    @Test("wide, combining and control characters read as keys the engine does not draw (F13)")
    func unguessableKeys() {
        #expect(PredictedKey(typed: "a") == .character("a"))
        #expect(PredictedKey(typed: " ") == .character(" "))
        #expect(PredictedKey(typed: "漢") == .other)
        #expect(PredictedKey(typed: "👩\u{200D}💻") == .other)
        #expect(PredictedKey(typed: "e\u{0301}") == .other)
        #expect(PredictedKey(typed: "\t") == .other)
        #expect(PredictedKey(typed: "\u{7f}") == .other)
    }

    // MARK: Ends of a screen (F8, F9, F10, F20, F32)

    @Test("a screen of another size ends every guess (F8, F32)")
    func resizeKills() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.receive(screen(columns: 30), sequence: 2, at: at(20))
        #expect(engine.guesses.isEmpty)
    }

    @Test("reset ends every guess and forgets the keys still waiting for a reply (F9, F10)")
    func resetKills() {
        var engine = started()
        engine.accept(keys("ab"), at: at(10))
        engine.reset(at: at(20))
        #expect(engine.guesses.isEmpty)
        engine.fenced(2, .sent(afterSeq: 1), at: at(30))
        #expect(engine.guesses.isEmpty)
    }

    @Test("a reply for more keys than were accepted is a desync and ends every guess")
    func desyncKills() {
        var engine = started()
        engine.accept(keys("ab"), at: at(10))
        engine.fenced(5, .sent(afterSeq: 1), at: at(20))
        #expect(engine.guesses.isEmpty)
    }

    @Test("keys that made no guess still count when a reply names how many it carried")
    func repliesCountEveryKey() {
        var engine = started()
        engine.accept([.character("a"), .other, .character("b")], at: at(10))
        engine.fenced(1, .sent(afterSeq: 1), at: at(20))
        engine.fenced(1, .sent(afterSeq: 1), at: at(21))
        engine.fenced(1, .sent(afterSeq: 1), at: at(22))
        #expect(engine.guesses.allSatisfy { $0.fence == 1 })
        #expect(engine.guesses.count == 2)
    }

    // MARK: Replies that lag a screen, a reset and a missing fence (review of 8a56a76)

    @Test("a screen that shows a key's echo before its reply arrives does not take the key twice")
    func echoBeforeTheReplyIsDrawnOnce() {
        var engine = started()
        engine.accept(keys("h"), at: at(10))
        engine.receive(screen("h"), sequence: 2, at: at(40))
        let before = engine.render(on: screen("h"))
        #expect(draft(before) == "h")
        engine.fenced(1, .sent(afterSeq: 1), at: at(50))
        #expect(engine.guesses.isEmpty)
        let after = screen("h")
        #expect(draft(engine.render(on: after)) == "h")
    }

    @Test("a screen that echoes both keys while only the first reply is in shows each once, and the second reply settles it")
    func twoEchoesOneReply() {
        var engine = started()
        engine.accept(keys("h"), at: at(10))
        engine.accept(keys("i"), at: at(12))
        engine.fenced(1, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("hi"), sequence: 2, at: at(40))
        #expect(draft(engine.render(on: screen("hi"))) == "hi")
        #expect(engine.guesses.count == 2)
        engine.fenced(1, .sent(afterSeq: 1), at: at(50))
        #expect(engine.guesses.isEmpty)
        #expect(draft(engine.render(on: screen("hi"))) == "hi")
    }

    @Test("an echo that is only in a newer screen is not drawn over a line that already holds earlier text twice")
    func partialEchoKeepsTheRest() {
        var engine = started()
        engine.accept(keys("ab"), at: at(10))
        engine.receive(screen("a"), sequence: 2, at: at(30))
        let drawn = engine.render(on: screen("a"))
        #expect(draft(drawn) == "ab")
        #expect(underlined(drawn) == "ab")
    }

    @Test("a reply for a write sent before a reset does not answer a key accepted after it")
    func staleReplyAfterReset() {
        var engine = started()
        engine.accept(keys("h"), at: at(10))
        engine.reset(at: at(20))
        engine.accept(keys("i"), at: at(30))
        #expect(engine.guesses.count == 1)
        engine.fenced(1, .failed, at: at(40))
        #expect(engine.guesses.count == 1)
        engine.fenced(1, .sent(afterSeq: 1), at: at(50))
        #expect(engine.guesses.first?.fence == 1)
    }

    @Test("a first write that carried no guess and came back unfenced turns guessing off (F31)")
    func firstUnfencedReplyWithNoGuess() {
        var engine = started()
        engine.accept([.other], at: at(10))
        engine.fenced(1, .unfenced, at: at(20))
        #expect(!engine.isEnabled)
        engine.accept(keys("a"), at: at(30))
        #expect(engine.guesses.isEmpty)
        #expect(!engine.hasDrawnGuess)
    }

    @Test("text the guesses never lead through, such as a paste or another viewer's typing, is not drawn over before the reply")
    func foreignDraftBeforeTheReplyStays() {
        var engine = started()
        engine.accept(keys("a"), at: at(10))
        engine.receive(screen("hello world"), sequence: 2, at: at(30))
        let drawn = engine.render(on: screen("hello world"))
        #expect(draft(drawn) == "hello world")
        #expect(underlined(drawn).isEmpty)
        engine.fenced(1, .sent(afterSeq: 1), at: at(40))
        #expect(engine.guesses.isEmpty)
    }

    @Test("a link gone quiet takes the drawn guesses away, and the epoch after draws nothing until an echo confirms")
    func staleLinkClearsAndGoesTentative() {
        var engine = started()
        engine.accept(keys("ab"), at: at(10))
        #expect(engine.hasDrawnGuess)
        engine.linkWentStale(at: at(20))
        engine.fenced(2, .sent(afterSeq: 1), at: at(22))
        #expect(engine.guesses.isEmpty)
        #expect(!engine.hasDrawnGuess)
        engine.accept(keys("c"), at: at(30))
        #expect(engine.guesses.count == 1)
        #expect(!engine.hasDrawnGuess)
        engine.fenced(1, .sent(afterSeq: 1), at: at(35))
        engine.receive(screen("c"), sequence: 2, at: at(60))
        engine.accept(keys("d"), at: at(70))
        #expect(engine.hasDrawnGuess)
    }

    @Test("the link's silence ends a guess before the guess's own clock does, and is not counted against the streak")
    func staleBoundaryComesBeforeExpiry() {
        var engine = started()
        engine.staleAfter = .milliseconds(200)
        engine.heard(at: at(0))
        engine.accept(keys("a"), at: at(10))
        #expect(engine.nextDeadline == at(200))
        engine.tick(at: at(210))
        #expect(engine.guesses.isEmpty)
        #expect(!engine.isPaused)
        for index in 0..<4 {
            engine.accept(keys("b"), at: at(220 + index))
            engine.tick(at: at(230 + index))
        }
        #expect(!engine.isPaused)
    }

    @Test("a key typed after the link went quiet is not guessed, and what was drawn goes with it")
    func keyAfterTheLinkWentQuiet() {
        var engine = started()
        engine.staleAfter = .milliseconds(200)
        engine.heard(at: at(0))
        engine.accept(keys("a"), at: at(10))
        #expect(engine.hasDrawnGuess)
        let changed = engine.accept(keys("b"), at: at(250))
        #expect(changed)
        #expect(!engine.hasDrawnGuess)
        #expect(engine.guesses.isEmpty)
    }

    @Test("a sound of the Host moves the freshness deadline")
    func hearingMovesTheDeadline() {
        var engine = started()
        engine.staleAfter = .milliseconds(200)
        engine.heard(at: at(0))
        engine.accept(keys("a"), at: at(10))
        engine.heard(at: at(150))
        engine.tick(at: at(260))
        #expect(engine.guesses.count == 1)
        engine.tick(at: at(360))
        #expect(engine.guesses.isEmpty)
    }

    @Test("the outcome names the guesses a screen confirmed and the ones taken away, once")
    func outcomeNamesGuessIDs() {
        var engine = started()
        engine.accept(keys("ab"), at: at(10))
        engine.fenced(2, .sent(afterSeq: 1), at: at(20))
        engine.receive(screen("a"), sequence: 2, at: at(40))
        var outcome = engine.takeOutcome()
        #expect(outcome.confirmed == [1])
        #expect(outcome.killed.isEmpty)
        engine.receive(screen("zz"), sequence: 3, at: at(60))
        outcome = engine.takeOutcome()
        #expect(outcome.killed == [2])
        #expect(engine.takeOutcome().killed.isEmpty)
    }

    @Test("rendering names the guesses its result draws, and none when the Host's own grid comes back")
    func renderingNamesWhatItDraws() {
        var engine = started()
        engine.accept(keys("ab"), at: at(10))
        let drawn = engine.rendering(on: screen())
        #expect(drawn.drawn == [1, 2])
        #expect(draft(drawn.grid) == "ab")
        let foreign = screen("hello world")
        let refused = engine.rendering(on: foreign)
        #expect(refused.drawn.isEmpty)
        #expect(refused.grid == foreign)
        #expect(engine.hasDrawnGuess)
    }

    // MARK: The click guard's input (F14)

    @Test("hasDrawnGuess is true exactly while the paint carries a guess")
    func drawnGuessFlag() {
        var engine = started()
        #expect(!engine.hasDrawnGuess)
        engine.accept(keys("a"), at: at(10))
        #expect(engine.hasDrawnGuess)
        engine.tick(at: at(900))
        #expect(!engine.hasDrawnGuess)
    }
}
