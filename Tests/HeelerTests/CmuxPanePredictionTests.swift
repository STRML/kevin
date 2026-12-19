import Foundation
import Testing

@testable import Heeler

/// A cmux pane that guesses what a viewer types into Claude Code's box: what is painted before the
/// Host has answered, and what takes a guess away. Every wait has a deadline that records an issue.
@MainActor
@Suite("cmux pane prediction")
struct CmuxPanePredictionTests {
    private static let columns = 60
    private static let rows = 10
    private static let inputRow = 4
    private static let rule = String(repeating: "─", count: columns)
    private static let reverse = CmuxGrid.Style(flags: [.inverse])

    /// A pane that has read the first screen, with its typed writes held until `release`.
    @MainActor private final class Fixture {
        let surfaceID = UUID().uuidString
        let model = CmuxVTModel(columns: CmuxPanePredictionTests.columns, rows: CmuxPanePredictionTests.rows)
        var gate = ScriptedTransportCallGate()
        var attach: CmuxPaneAttach?
        var session: TerminalAttachSession?
        var reply: CmuxReply?
        var failure: (any Error)?
        var typed: [CmuxPaneAttach.Input] = []
        var pump: Task<Void, Never>?
        var painted = 0
        /// Whether any painted frame ever carried an underlined guess, even one taken away again at once.
        var drewAGuess = false
        var heard: ContinuousClock.Instant

        var activeProgram: ChatProgram?

        init(
            locator: PredictionEngine.Locator? = CmuxEditorLocator.claude,
            program: ChatProgram? = nil,
            usesDynamicProgram: Bool = false,
            isPredictable: Bool = true,
            heard: ContinuousClock.Instant = ContinuousClock.now, staleAfter: Duration = .seconds(7),
            expiryFloor: Duration = PredictionEngine.expiryFloor
        ) {
            self.heard = heard
            self.activeProgram = program
            let programProvider: (@MainActor () -> ChatProgram?)? =
                usesDynamicProgram ? { @MainActor [weak self] in self?.activeProgram } : nil
            let predictableProvider: @MainActor () -> Bool =
                if usesDynamicProgram {
                    { @MainActor [weak self] in
                        guard let current = self?.activeProgram else { return false }
                        return CmuxEditorLocator.locator(for: current) != nil
                    }
                } else {
                    { @MainActor in isPredictable }
                }
            let attach = CmuxPaneAttach(
                surfaceID: surfaceID,
                write: { [weak self] input in self?.typed.append(input) },
                typedWrite: { [weak self] input in
                    guard let self else { return nil }
                    typed.append(input)
                    let currentGate = self.gate
                    await currentGate.waitUntilOpen()
                    if let failure { throw failure }
                    return reply
                },
                predictionLocator: locator,
                predictionProgram: programProvider,
                isPredictable: predictableProvider,
                lastHeard: { [weak self] in self?.heard ?? ContinuousClock.now },
                linkStaleAfter: staleAfter, predictionExpiryFloor: expiryFloor, release: {})
            self.attach = attach
            let session = attach.open(columns: CmuxPanePredictionTests.columns, rows: CmuxPanePredictionTests.rows)
            self.session = session
            pump = Task { [weak self] in
                do {
                    for try await bytes in session.output {
                        guard let self else { return }
                        model.feed(bytes)
                        painted += 1
                        if !underlined().isEmpty { drewAGuess = true }
                    }
                } catch {}
            }
        }

        func receive(_ grid: CmuxGrid, sequence: Int) {
            attach?.receive(grid, sequence: sequence)
        }

        /// What the view does for typed keys: the pane hears them first, then the queue writes them.
        func type(_ text: String, guessing: Bool = true) {
            attach?.predict(Data(text.utf8), guessing: guessing)
            session?.send(Data(text.utf8))
        }

        func row(_ index: Int = CmuxPanePredictionTests.inputRow) -> String {
            model.screen[index].map { $0.visibleText.isEmpty ? " " : $0.visibleText }.joined()
        }

        func underlined(_ index: Int = CmuxPanePredictionTests.inputRow) -> String {
            model.screen[index].filter { $0.style.flags.contains(.underline) }.map(\.visibleText).joined()
        }

        func finish() async {
            await gate.open()
            pump?.cancel()
            await session?.end()
        }
    }

    private func box(_ draft: String = "", sequence _: Int = 0) -> CmuxGrid {
        var spans = [
            CmuxGrid.Span(row: 0, column: 0, text: "⏺ Done.", style: .default),
            CmuxGrid.Span(row: 3, column: 0, text: Self.rule, style: .default),
            CmuxGrid.Span(row: 4, column: 0, text: "❯\u{00A0}", style: .default),
            CmuxGrid.Span(row: 5, column: 0, text: Self.rule, style: .default),
        ]
        if !draft.isEmpty { spans.append(CmuxGrid.Span(row: 4, column: 2, text: draft, style: .default)) }
        spans.append(CmuxGrid.Span(row: 4, column: 2 + draft.count, text: " ", style: Self.reverse))
        return CmuxGrid(surfaceID: "", columns: Self.columns, rows: Self.rows, rowSpans: spans, anchor: "screen")
    }

    private func settles(
        _ condition: () -> Bool, within limit: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("The condition did not hold within \(limit).", sourceLocation: sourceLocation)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func quiet() async throws { try await Task.sleep(for: .milliseconds(150)) }

    private func ready(_ fixture: Fixture) async throws {
        fixture.receive(box().with(surfaceID: fixture.surfaceID), sequence: 1)
        try await settles { fixture.painted > 0 && fixture.row().hasPrefix("❯") }
    }

    @Test(.timeLimit(.minutes(1)))
    func aTypedKeyIsDrawnUnderlinedBeforeTheHostHasAnsweredAndConfirmedByTheScreenThatShowsIt() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.type("hi")
        try await settles { fixture.underlined() == "hi" }
        #expect(fixture.row().dropFirst(2).hasPrefix("hi"))
        #expect(fixture.typed == [.text("hi")])
        fixture.reply = CmuxReply(afterSeq: 1)
        await fixture.gate.open()
        fixture.receive(box("hi").with(surfaceID: fixture.surfaceID), sequence: 2)
        try await settles { fixture.underlined().isEmpty && fixture.row().dropFirst(2).hasPrefix("hi") }
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func everyPaintThatCarriesAGuessHasItsOwnMarkNamingTheNewestGuessItDrew() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.type("h")
        try await settles { fixture.underlined() == "h" }
        let first = try #require(fixture.attach?.takePaintMark())
        #expect(first.contains("new=1 drawn=1"))
        #expect(fixture.attach?.takePaintMark() == nil)
        fixture.type("i")
        try await settles { fixture.underlined() == "hi" }
        let second = try #require(fixture.attach?.takePaintMark())
        #expect(second.contains("new=2 drawn=2"))
        #expect(first != second)
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func twoKeysAcceptedBeforeTheRendererReadsAreNamedInTheOnePaintThatCarriesThem() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.pump?.cancel()
        try await quiet()
        fixture.attach?.predict(Data("h".utf8), guessing: true)
        fixture.attach?.predict(Data("i".utf8), guessing: true)
        var output = try #require(fixture.session).output.makeAsyncIterator()
        let bytes = try #require(try await output.next())
        fixture.model.feed(bytes)
        let mark = try #require(fixture.attach?.takePaintMark())
        #expect(mark.contains("new=1,2 drawn=2"))
        #expect(fixture.underlined() == "hi")
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFrameTheGuessWasNotDrawnOnIsNotMarkedAsCarryingIt() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.pump?.cancel()
        try await quiet()
        fixture.attach?.predict(Data("h".utf8), guessing: true)
        fixture.receive(box("hello world").with(surfaceID: fixture.surfaceID), sequence: 2)
        var output = try #require(fixture.session).output.makeAsyncIterator()
        let bytes = try #require(try await output.next())
        fixture.model.feed(bytes)
        #expect(fixture.row().dropFirst(2).hasPrefix("hello world"))
        #expect(fixture.underlined().isEmpty)
        #expect(fixture.attach?.takePaintMark() == nil)
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func twoPanesNameTheirMarksApart() async throws {
        let first = Fixture()
        let second = Fixture()
        try await ready(first)
        try await ready(second)
        first.type("a")
        second.type("a")
        try await settles { first.underlined() == "a" && second.underlined() == "a" }
        let one = try #require(first.attach?.takePaintMark())
        let two = try #require(second.attach?.takePaintMark())
        #expect(one.split(separator: " ").first != two.split(separator: " ").first)
        await first.finish()
        await second.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func aScreenThatContradictsTheGuessTakesItAwayAtOnce() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.type("hi")
        try await settles { fixture.underlined() == "hi" }
        fixture.reply = CmuxReply(afterSeq: 1)
        await fixture.gate.open()
        fixture.receive(box("xy").with(surfaceID: fixture.surfaceID), sequence: 2)
        try await settles { fixture.underlined().isEmpty && fixture.row().dropFirst(2).hasPrefix("xy") }
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func aWriteTheHostQueuedTakesTheGuessAway() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.type("hi")
        try await settles { fixture.underlined() == "hi" }
        fixture.reply = CmuxReply(queued: true)
        await fixture.gate.open()
        try await settles { fixture.underlined().isEmpty && !fixture.row().dropFirst(2).hasPrefix("hi") }
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func aPaneWithNoLocatorNeverDrawsAGuess() async throws {
        let fixture = Fixture(locator: nil)
        try await ready(fixture)
        fixture.type("hi")
        try await settles { fixture.typed == [.text("hi")] }
        try await quiet()
        #expect(fixture.underlined().isEmpty)
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func aProgramTheLocatorDoesNotReadNeverGetsAGuess() async throws {
        let fixture = Fixture(isPredictable: false)
        try await ready(fixture)
        fixture.type("hi")
        try await settles { fixture.typed == [.text("hi")] }
        try await quiet()
        #expect(fixture.underlined().isEmpty)
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func bytesThatAreNotTheUserTypingDrawNothing() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.type("secret", guessing: false)
        try await settles { fixture.typed == [.text("secret")] }
        try await quiet()
        #expect(fixture.underlined().isEmpty)
        #expect(!fixture.row().contains("secret"))
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func aResizeTakesTheGuessAway() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.type("hi")
        try await settles { fixture.underlined() == "hi" }
        fixture.session?.resize(cols: Self.columns - 10, rows: Self.rows)
        try await settles { !fixture.row().dropFirst(2).hasPrefix("hi") }
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func aLinkTheHostHasNotSpokenOnForLongerThanTheFreshnessTimeGetsNoGuess() async throws {
        let fixture = Fixture(staleAfter: .milliseconds(50))
        try await ready(fixture)
        try await quiet()
        fixture.type("hi")
        try await settles { fixture.typed == [.text("hi")] }
        try await quiet()
        #expect(fixture.underlined().isEmpty)
        #expect(!fixture.drewAGuess)
        await fixture.finish()
    }

    /// The guess's own time is thirty seconds, so only the link going quiet can take it away.
    @Test(.timeLimit(.minutes(1)))
    func aGuessDrawnJustBeforeTheLinkGoesQuietIsTakenAwayWhenItDoes() async throws {
        let fixture = Fixture(staleAfter: .milliseconds(400), expiryFloor: .seconds(30))
        try await ready(fixture)
        fixture.heard = ContinuousClock.now
        fixture.type("hi")
        try await settles { fixture.underlined() == "hi" }
        try await settles { fixture.underlined().isEmpty && !fixture.row().dropFirst(2).hasPrefix("hi") }
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFingerThatStartsScrollingTakesTheGuessAway() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.type("hi")
        try await settles { fixture.underlined() == "hi" }
        fixture.session?.beginScrollDrag()
        try await settles { fixture.underlined().isEmpty && !fixture.row().dropFirst(2).hasPrefix("hi") }
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func aSlashTypedIntoTheEmptyBoxIsNotDrawnBecauseItOpensAList() async throws {
        let fixture = Fixture()
        try await ready(fixture)
        fixture.type("/")
        try await settles { fixture.typed == [.text("/")] }
        try await quiet()
        #expect(fixture.underlined().isEmpty)
        await fixture.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func dynamicProgramSwitchesFromShellToAgyAndPredictsTypedKeys() async throws {
        let ruleStyle = CmuxGrid.Style(foreground: .palette(8))
        let promptStyle = CmuxGrid.Style(foreground: .palette(12))
        let dim = CmuxGrid.Style(flags: [.faint])
        func agyBox(_ draft: String = "") -> CmuxGrid {
            var spans = [
                CmuxGrid.Span(row: 0, column: 0, text: "Done.", style: .default),
                CmuxGrid.Span(row: 3, column: 0, text: Self.rule, style: ruleStyle),
                CmuxGrid.Span(row: 4, column: 0, text: "> ", style: promptStyle),
                CmuxGrid.Span(row: 5, column: 0, text: Self.rule, style: ruleStyle),
                CmuxGrid.Span(row: 6, column: 0, text: "? for shortcuts", style: dim),
            ]
            if !draft.isEmpty {
                spans.append(CmuxGrid.Span(row: 4, column: 2, text: draft, style: .default))
            }
            return CmuxGrid(
                surfaceID: "", columns: Self.columns, rows: Self.rows,
                cursor: .init(row: 4, column: 2 + draft.count, visible: true),
                rowSpans: spans, anchor: "screen")
        }

        let fixture = Fixture(program: nil, usesDynamicProgram: true)
        fixture.receive(agyBox().with(surfaceID: fixture.surfaceID), sequence: 1)
        try await settles { fixture.painted > 0 && fixture.row().hasPrefix(">") }

        // While the pane is still reported as a non-predictable shell, typing does not guess.
        fixture.type("x")
        try await settles { fixture.typed == [.text("x")] }
        try await quiet()
        #expect(fixture.underlined().isEmpty)
        fixture.reply = CmuxReply(afterSeq: 1)
        await fixture.gate.open()
        fixture.receive(agyBox().with(surfaceID: fixture.surfaceID), sequence: 2)
        fixture.gate = ScriptedTransportCallGate()

        // Once agy is detected in the pane, typing predicts immediately and confirms on echo.
        fixture.activeProgram = .agy
        fixture.type("hi")
        try await settles { fixture.underlined() == "hi" }
        #expect(fixture.row().dropFirst(2).hasPrefix("hi"))
        fixture.reply = CmuxReply(afterSeq: 2)
        await fixture.gate.open()
        fixture.receive(agyBox("hi").with(surfaceID: fixture.surfaceID), sequence: 3)
        try await settles { fixture.underlined().isEmpty && fixture.row().dropFirst(2).hasPrefix("hi") }
        await fixture.finish()
    }
}

private extension CmuxGrid {
    func with(surfaceID: String) -> CmuxGrid {
        var grid = self
        grid.surfaceID = surfaceID
        return grid
    }
}
