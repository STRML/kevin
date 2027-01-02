import Foundation
import Testing

@testable import Heeler

@MainActor
struct CmuxPaneAttachTests {
    @Test func aTouchTargetsOnlyTheDisplayedLiveCell() async throws {
        let wheel = Wheel()
        let session = try await wheel.open(columns: 20, rows: 6, paneColumns: 10, paneRows: 9)
        let attach = try #require(wheel.attach)
        let rows = Array(repeating: "", count: 6)
        let size = CmuxGrid.Size(columns: 20, rows: 6)
        let cell = try #require(attach.mouseTarget(column: 7, row: 1, size: size, viewport: rows))
        #expect(cell.column == 7 && cell.row == 4)
        #expect(attach.mouseTarget(column: 10, row: 1, size: size, viewport: rows) == nil)
        #expect(attach.mouseTarget(column: 0, row: 6, size: size, viewport: rows) == nil)
        #expect(attach.mouseTarget(column: 7, row: 1, size: size, viewport: ["old"] + rows.dropFirst()) == nil)
        attach.click(cell)
        try await settles { wheel.writes.count == 1 }
        if case .click(let sent, _)? = wheel.writes.first {
            #expect(sent.column == 7 && sent.row == 4)
        } else { Issue.record("Expected one cmux click") }
        wheel.paint(mouse: false)
        attach.click(cell)
        try await session.sendAcknowledged(Data("x".utf8))
        #expect(wheel.writes.count == 2)
        #expect(wheel.writes.last == .text("x"))
        await session.end()
    }

    /// What the dialog is read from: the rows it was last read on, the row each choice sits on, and which dialog it is.
    @MainActor private final class Shown {
        var lines: [String] = []
        var dialog: DialogFingerprint?
        var rows: [TerminalDialogChoice: Int] = [.option(2): 2, .option(1): 4, .option(3): 3]
    }

    @MainActor private struct HeldTap {
        let wheel = Wheel()
        let session: TerminalAttachSession
        let attach: CmuxPaneAttach
        let confirmation = TerminalClickConfirmation()
        let shown = Shown()
        let size = CmuxGrid.Size(columns: 20, rows: 6)
        let large = TerminalClickConfirmation.Reading(choice: .option(2), label: "Large", confirms: true)
        let small = TerminalClickConfirmation.Reading(choice: .option(1), label: "Small", confirms: true)

        init() async throws {
            session = try await wheel.open(columns: 20, rows: 6, paneColumns: 20, paneRows: 6)
            attach = try #require(wheel.attach)
            confirmation.deliver = { [attach] in attach.click($0) }
            confirmation.resolve = { [attach, size, shown] choice, dialog in
                guard dialog == shown.dialog, let row = shown.rows[choice] else { return nil }
                let viewport = shown.lines + Array(repeating: "", count: max(0, size.rows - shown.lines.count))
                return attach.mouseTarget(column: 3, row: row, size: size, viewport: viewport)
            }
        }

        func reading(_ choice: TerminalDialogChoice, _ label: String, of dialog: DialogFingerprint?) -> TerminalClickConfirmation.Reading {
            .init(choice: choice, label: label, confirms: true, dialog: dialog)
        }

        /// Paints `lines` as the screen, and waits until the pane would aim a click at it.
        func paint(_ lines: [String], sequence: Int) async throws {
            shown.lines = lines
            wheel.paint(columns: 20, rows: 6, mouse: true, lines: lines, sequence: sequence)
            let viewport = lines + Array(repeating: "", count: max(0, size.rows - lines.count))
            let deadline = ContinuousClock.now + .seconds(10)
            while attach.mouseTarget(column: 3, row: 2, size: size, viewport: viewport) == nil {
                guard ContinuousClock.now < deadline else {
                    Issue.record("The pane never showed the painted screen within 10 seconds.")
                    throw SettleTimeout()
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func cell(row: Int, showing lines: [String] = []) throws -> CmuxPaneAttach.MouseTarget {
            let viewport = lines + Array(repeating: "", count: max(0, size.rows - lines.count))
            return try #require(attach.mouseTarget(column: 3, row: row, size: size, viewport: viewport))
        }

        func quiet() async throws { try await Task.sleep(for: .milliseconds(50)) }

        func clicks() -> [[Int]] {
            wheel.writes.compactMap { input -> [Int]? in
                guard case .click(let target, _) = input else { return nil }
                return [target.column, target.row]
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aTapOnAChoiceIsHeldWithoutAClickUntilSendDeliversExactlyOne() async throws {
        let held = try await HeldTap()
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        try await held.quiet()
        #expect(held.confirmation.held?.label == "Large")
        #expect(held.wheel.writes.isEmpty)
        held.confirmation.send()
        try await settles { !held.wheel.writes.isEmpty }
        try await held.quiet()
        #expect(held.clicks() == [[3, 2]])
        #expect(held.confirmation.held == nil)
        held.confirmation.send()
        try await held.quiet()
        #expect(held.clicks().count == 1)
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aSecondTapOnTheSameChoiceSendsOneClick() async throws {
        let held = try await HeldTap()
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        try await settles { !held.wheel.writes.isEmpty }
        try await held.quiet()
        #expect(held.clicks() == [[3, 2]])
        #expect(held.confirmation.held == nil)
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func cancelWritesNothing() async throws {
        let held = try await HeldTap()
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        held.confirmation.cancel()
        held.confirmation.send()
        try await held.quiet()
        #expect(held.confirmation.held == nil)
        #expect(held.wheel.writes.isEmpty)
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aTapOnAnotherChoiceMovesTheSelectionAndSendsThatCell() async throws {
        let held = try await HeldTap()
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        held.confirmation.tap(try held.cell(row: 4), reading: held.small, enabled: true)
        try await held.quiet()
        #expect(held.wheel.writes.isEmpty)
        #expect(held.confirmation.held?.label == "Small")
        held.confirmation.send()
        try await settles { !held.wheel.writes.isEmpty }
        try await held.quiet()
        #expect(held.clicks() == [[3, 4]])
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aScreenThatChangedUnderAHeldTapReceivesNoClick() async throws {
        let held = try await HeldTap()
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        held.wheel.paint(columns: 20, rows: 6, mouse: true, lines: ["next question"], sequence: 1)
        held.confirmation.send()
        try await held.quiet()
        #expect(held.wheel.writes.isEmpty)
        await held.session.end()
    }

    private func dialogFingerprint(_ fixture: String) throws -> DialogFingerprint {
        try #require(BlockedDialogParser.parse(ScreenFixture.screen(fixture), program: .claude).dialog).fingerprint
    }

    /// The pane's output must be read for a painted screen to reach it.
    private func reading(_ session: TerminalAttachSession) -> Task<Void, Never> {
        Task { var output = session.output.makeAsyncIterator(); while !Task.isCancelled, (try? await output.next()) != nil {} }
    }

    @Test(.timeLimit(.minutes(1))) func aTapOnTheSameChoiceOfAnotherDialogStartsANewHoldWithoutSending() async throws {
        let held = try await HeldTap()
        let colours = try dialogFingerprint("claude-39-c8-phone-question-titled-rule")
        let sizes = try dialogFingerprint("claude-08-c4-auq-q1")
        #expect(colours != sizes)
        held.confirmation.tap(try held.cell(row: 2), reading: held.reading(.option(2), "Large", of: colours), enabled: true)
        #expect(held.confirmation.tap(try held.cell(row: 2), reading: held.reading(.option(2), "Green", of: sizes), enabled: true))
        try await held.quiet()
        #expect(held.confirmation.held?.label == "Green")
        #expect(held.wheel.writes.isEmpty)
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aStatusLineRepaintingEverySecondStillLetsSendClickTheChoiceOnce() async throws {
        let held = try await HeldTap()
        let question = try dialogFingerprint("claude-39-c8-phone-question-titled-rule")
        held.shown.dialog = question
        held.confirmation.tap(try held.cell(row: 2), reading: held.reading(.option(2), "Large", of: question), enabled: true)
        let painting = reading(held.session)
        defer { painting.cancel() }
        for second in 1...5 { try await held.paint(["working \(second)s"], sequence: second) }
        held.confirmation.send()
        try await settles { !held.wheel.writes.isEmpty }
        try await held.quiet()
        #expect(held.clicks() == [[3, 2]])
        #expect(held.confirmation.held == nil)
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func sendAfterTheDialogShiftedDownOneRowClicksTheMovedRow() async throws {
        let held = try await HeldTap()
        let question = try dialogFingerprint("claude-39-c8-phone-question-titled-rule")
        held.shown.dialog = question
        held.confirmation.tap(try held.cell(row: 2), reading: held.reading(.option(2), "Large", of: question), enabled: true)
        let painting = reading(held.session)
        defer { painting.cancel() }
        held.shown.rows[.option(2)] = 3
        try await held.paint(["", "", "", "  2. Large"], sequence: 1)
        held.confirmation.send()
        try await settles { !held.wheel.writes.isEmpty }
        try await held.quiet()
        #expect(held.clicks() == [[3, 3]])
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func sendWithNoCellToAimAtWritesNothingAndKeepsTheHoldForTheNextSend() async throws {
        let held = try await HeldTap()
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        held.shown.rows[.option(2)] = nil
        held.confirmation.send()
        try await held.quiet()
        #expect(held.wheel.writes.isEmpty)
        #expect(held.confirmation.held?.label == "Large")
        held.shown.rows[.option(2)] = 2
        held.confirmation.send()
        try await settles { !held.wheel.writes.isEmpty }
        try await held.quiet()
        #expect(held.clicks() == [[3, 2]])
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func sendAfterInputWasAcceptedSinceTheTapWritesNothing() async throws {
        let held = try await HeldTap()
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        held.attach.invalidateScreenInput()
        held.confirmation.send()
        try await held.quiet()
        #expect(held.wheel.writes.isEmpty)
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aTapSpentOnTheConfirmationConsumesTheKeyboardAction() async throws {
        let held = try await HeldTap()
        let toggle = TerminalClickConfirmation.Reading(choice: .option(3), label: "Medium", confirms: false)
        #expect(held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true))
        #expect(held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true))
        #expect(!held.confirmation.tap(try held.cell(row: 3), reading: toggle, enabled: true))
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        #expect(held.confirmation.tap(try held.cell(row: 0), reading: nil, enabled: true))
        #expect(!held.confirmation.tap(try held.cell(row: 0), reading: nil, enabled: true))
        #expect(!held.confirmation.tap(try held.cell(row: 4), reading: held.small, enabled: false))
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aToggleOrAnOffSettingClicksAtOnceAndReleasesWhatWasHeld() async throws {
        let held = try await HeldTap()
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        let toggle = TerminalClickConfirmation.Reading(choice: .option(3), label: "Medium", confirms: false)
        held.confirmation.tap(try held.cell(row: 3), reading: toggle, enabled: true)
        try await settles { !held.wheel.writes.isEmpty }
        try await held.quiet()
        #expect(held.clicks() == [[3, 3]])
        #expect(held.confirmation.held == nil)
        held.confirmation.tap(try held.cell(row: 5), reading: held.small, enabled: false)
        try await settles { held.clicks().count == 2 }
        try await held.quiet()
        #expect(held.clicks() == [[3, 3], [3, 5]])
        #expect(held.confirmation.held == nil)
        await held.session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aTapOutsideEveryChoiceClearsAHeldTapAndOtherwiseClicks() async throws {
        let held = try await HeldTap()
        held.confirmation.tap(try held.cell(row: 2), reading: held.large, enabled: true)
        held.confirmation.tap(try held.cell(row: 0), reading: nil, enabled: true)
        try await held.quiet()
        #expect(held.confirmation.held == nil)
        #expect(held.wheel.writes.isEmpty)
        held.confirmation.tap(try held.cell(row: 0), reading: nil, enabled: true)
        try await settles { !held.wheel.writes.isEmpty }
        try await held.quiet()
        #expect(held.clicks() == [[3, 0]])
        await held.session.end()
    }

    @Test func aPrimaryScreenMustEchoItsLiveAnchorForAClick() async throws {
        let wheel = Wheel()
        let session = try await wheel.open(columns: 8, rows: 2, paneColumns: 8, paneRows: 2, screen: .primary)
        let attach = try #require(wheel.attach)
        let size = CmuxGrid.Size(columns: 8, rows: 2)
        #expect(attach.mouseTarget(column: 1, row: 0, size: size, viewport: ["", ""]) == nil)
        await session.end()
    }

    @Test func successiveDictationHypothesesSendOneGraphemeEditAndPreserveThePrefix() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let pane = CmuxPaneAttach(surfaceID: "P", write: { writes.append($0) }, release: {})
        let session = pane.open()
        let before = "run this: cafe\u{301} 👩‍💻 now"
        #expect(pane.replaceText(from: before, to: "run this: ", starting: true))
        #expect(pane.replaceText(from: "run this: ", to: "run this: café 👩‍💻 later", starting: false))
        #expect(pane.replaceText(from: "run this: café 👩‍💻 later", to: "run this: café 👩‍💻 soon", starting: true))
        #expect(pane.hasPendingInput)
        try await session.sendAcknowledged(Data("\r".utf8))
        #expect(writes == [.text("\u{7f}\u{7f}\u{7f}soon"), .key("enter")])
        await session.end()
    }

    @Test func UIKitSelectionDeleteAndInsertionProduceOneTerminalWrite() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let pane = CmuxPaneAttach(surfaceID: "P", write: { writes.append($0) }, release: {})
        let session = pane.open()
        let controller = TerminalInputController()
        let generation = controller.beginSession(writer: { session.send($0) }, cmuxPane: pane)
        controller.sessionDidBecomeLive(generation)
        let view = TerminalScreenView.makeConfiguredTerminal()
        view.inputController = controller
        view.insertText("run: café 👩‍💻")
        let start = try #require(view.position(from: view.beginningOfDocument, offset: 5))
        view.selectedTextRange = view.textRange(from: start, to: view.endOfDocument)
        view.deleteBackward()
        view.insertText("café done")
        try await session.sendAcknowledged(Data("\r".utf8))
        #expect(writes == [.text("\u{7f}done"), .key("enter")])
        await session.end()
    }

    @Test func anOldUIKitReplacementCannotEraseTextOnTheNextAttach() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let first = CmuxPaneAttach(surfaceID: "P", write: { _ in }, release: {})
        let second = CmuxPaneAttach(surfaceID: "P", write: { writes.append($0) }, release: {})
        let session = second.open()
        let controller = TerminalInputController()
        let old = controller.beginSession(writer: { _ in }, cmuxPane: first)
        controller.sessionDidBecomeLive(old)
        let view = TerminalScreenView.makeConfiguredTerminal()
        view.inputController = controller
        view.insertText("old line")
        let range = try #require(view.textRange(from: view.beginningOfDocument, to: view.endOfDocument))
        controller.endSession(old)
        let new = controller.beginSession(writer: { session.send($0) }, cmuxPane: second)
        controller.sessionDidBecomeLive(new)
        view.replace(range, withText: "old correction")
        try await session.sendAcknowledged(Data("n".utf8))
        #expect(writes == [.text("n")])
        #expect(view.offset(from: view.beginningOfDocument, to: view.endOfDocument) == 0)
        await session.end()
    }

    @Test func disablingAndReenablingTheSameViewExpiresAnUnsentHypothesis() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let pane = CmuxPaneAttach(surfaceID: "P", write: { writes.append($0) }, release: {})
        let session = pane.open()
        let controller = TerminalInputController()
        let gen = controller.beginSession(writer: { session.send($0) }, cmuxPane: pane)
        controller.sessionDidBecomeLive(gen)
        let view = TerminalScreenView.makeConfiguredTerminal()
        view.inputController = controller
        view.insertText("prefix old")
        let original = try #require(view.textRange(from: view.beginningOfDocument, to: view.endOfDocument))
        view.replace(original, withText: "prefix longer")
        let pending = try #require(view.textRange(from: view.beginningOfDocument, to: view.endOfDocument))
        controller.isEnabled = false
        controller.isEnabled = true
        view.replace(pending, withText: "guess")
        try await session.sendAcknowledged(Data("x".utf8))
        #expect(writes == [.text("x")])
        #expect(view.offset(from: view.beginningOfDocument, to: view.endOfDocument) == 0)
        await session.end()
    }

    @Test func closingAnAttachDiscardsItsDictationHypothesis() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let pane = CmuxPaneAttach(surfaceID: "P", write: { writes.append($0) }, release: {})
        let session = pane.open()
        #expect(pane.replaceText(from: "read 👩‍💻", to: "read done", starting: true))
        pane.finish()
        await session.end()
        #expect(writes.isEmpty)
    }

    @Test func anAttachDeliversItsGridEmitsInitialModesAndStopsWritingWhenThePaneCloses() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        var received: [CmuxGrid] = []
        var releases = 0
        let attach = CmuxPaneAttach(surfaceID: pane, write: { writes.append($0) }, release: { releases += 1 })
        attach.onGridReceived = { received.append($0) }
        let session = attach.open()
        var output = session.output.makeAsyncIterator()
        attach.receive(nil)
        attach.receive(CmuxGrid(surfaceID: UUID().uuidString, columns: 10, rows: 3,
                                rowSpans: [.init(row: 0, column: 0, text: "wrong")]))
        attach.receive(CmuxGrid(surfaceID: pane, columns: 10, rows: 3,
                                rowSpans: [.init(row: 0, column: 0, text: "right")]))
        let modeBytes = try #require(try await output.next())
        #expect(String(decoding: modeBytes, as: UTF8.self).contains("\u{1B}[?1049l"))
        #expect(received.count == 1)
        #expect(received[0].rowTexts.first?.trimmingCharacters(in: .whitespaces) == "right")
        attach.receive(nil)
        try await session.sendAcknowledged(Data("hello\r".utf8))
        #expect(writes == [.text("hello"), .key("enter")])
        attach.finish(throwing: TerminalProgramEnd.finished)
        do {
            _ = try await output.next()
            Issue.record("The closed pane still supplied output")
        } catch TerminalProgramEnd.finished {}
        await #expect(throws: (any Error).self) { try await session.sendAcknowledged(Data("late".utf8)) }
        #expect(writes == [.text("hello"), .key("enter")])
        await session.end()
        await session.end()
        #expect(releases == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aViewNotBeingViewedClipsLocallyAndRepaintsOnRotationWithoutTakingThePane() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let viewer = CmuxPaneAttach(surfaceID: pane, write: { writes.append($0) }, release: {})
        let session = viewer.open(columns: 4, rows: 2)
        var output = session.output.makeAsyncIterator()
        let grid = CmuxGrid(surfaceID: pane, columns: 10, rows: 2,
                            rowSpans: [.init(row: 0, column: 0, text: "abc"),
                                       .init(row: 0, column: 4, text: "hidden")])
        viewer.receive(grid)
        _ = try #require(try await output.next())
        var store = TerminalRowStore()
        _ = store.ingest(grid, localColumns: 4, localRows: 2)
        #expect(!store.bodyRows[0].plainText.contains("hid"))
        let reports = try #require(session.sizeReports)
        var sizes = reports.makeAsyncIterator()
        let initial = try #require(await sizes.next())
        #expect(initial.isSetElsewhere && initial.offersSizeTakeOver)
        session.resize(cols: 12, rows: 2)
        _ = store.ingest(grid, localColumns: 12, localRows: 2)
        #expect(store.bodyRows[0].plainText.contains("hidden"))
        await session.end()
        #expect(writes.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func resizeNeverAsksCmuxForSingleRowSliverDuringRotation() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: pane, sizeSettle: .milliseconds(15), write: { writes.append($0) }, release: {})
        let session = attach.open(columns: 81, rows: 39, fitting: true)
        try await settles { !writes.isEmpty }
        // Exact sequence observed during Duo Fold rotation/keyboard transitions.
        session.resize(cols: 118, rows: 1)
        try await Task.sleep(for: .milliseconds(60))
        session.resize(cols: 118, rows: 16)
        try await settles { writes.contains(.viewport(118, 16, take: false)) }
        session.resize(cols: 81, rows: 1)
        try await Task.sleep(for: .milliseconds(60))
        let requestedRows = writes.compactMap { input -> Int? in
            if case .viewport(_, let rows, _) = input { return rows }
            return nil
        }
        #expect(!requestedRows.isEmpty)
        #expect(requestedRows.allSatisfy { $0 >= 2 })
        await session.end()
    }

    @Test func directModeRendersLaggingServerGridWithoutHidingOrGarbling() {
        let scrollView = TerminalHistoryScrollView(frame: CGRect(x: 0, y: 0, width: 678, height: 300))
        scrollView.isDirectMode = true
        scrollView.updateMetrics(
            gridOrigin: .zero, cellSize: CGSize(width: 8, height: 16),
            columns: 81, rows: 17, fontSize: 12, fontFamily: nil, theme: .default)

        // Server render_grid is stuck at 81x39 while local viewport is 81x17.
        var spans: [CmuxGrid.Span] = []
        for r in 0..<39 {
            spans.append(.init(row: r, column: 0, text: String(format: "row-%02d ok", r)))
        }
        let lagging = CmuxGrid(
            surfaceID: "S1", renderEpoch: "e1", columns: 81, rows: 39, isFull: true,
            activeScreen: .alternate,
            cursor: .init(row: 38, column: 9, visible: true, shape: .block, blinking: false),
            modes: [], rowSpans: spans)
        scrollView.ingestLive(lagging)
        #expect(!scrollView.isHidden)
        let lines = (scrollView.liveViewportText() ?? "").components(separatedBy: "\n")
        #expect(lines.count == 17)
        #expect(lines.first?.hasPrefix("row-22 ok") == true)
        #expect(lines.last?.hasPrefix("row-38 ok") == true)

        // Rotate to wider landscape viewport while server is still stuck at 81x39.
        scrollView.updateMetrics(
            gridOrigin: .zero, cellSize: CGSize(width: 8, height: 16),
            columns: 118, rows: 13, fontSize: 12, fontFamily: nil, theme: .default)
        scrollView.ingestLive(lagging)
        #expect(!scrollView.isHidden)
        let rotated = (scrollView.liveViewportText() ?? "").components(separatedBy: "\n")
        #expect(rotated.count == 13)
        #expect(rotated.first?.hasPrefix("row-26 ok") == true)
        #expect(rotated.last?.hasPrefix("row-38 ok") == true)

        // Exact live case: server render_grid is shorter (81x33) than local viewport (81x39).
        // Alternate-screen TUI must bottom-align so the statusline sits flush at row 38.
        let shorter = CmuxGrid(
            surfaceID: "S1", renderEpoch: "e1", columns: 81, rows: 33, isFull: true,
            activeScreen: .alternate,
            cursor: .init(row: 32, column: 9, visible: true, shape: .block, blinking: false),
            modes: [], rowSpans: (0..<33).map { .init(row: $0, column: 0, text: String(format: "short-%02d", $0)) })
        scrollView.updateMetrics(
            gridOrigin: .zero, cellSize: CGSize(width: 8, height: 16),
            columns: 81, rows: 39, fontSize: 12, fontFamily: nil, theme: .default)
        scrollView.ingestLive(shorter)
        let padded = (scrollView.liveViewportText() ?? "").components(separatedBy: "\n")
        #expect(padded.count == 39)
        #expect(padded.prefix(6).allSatisfy { $0.isEmpty })
        #expect(padded.last?.hasPrefix("short-32") == true)
    }

    @Test(.timeLimit(.minutes(1))) func resyncTakesTheSizeAgainWithoutGivingItBackFirst() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: pane, sizeSettle: .milliseconds(15), write: { writes.append($0) }, release: {})
        attach.autoResyncDelay = .milliseconds(40)
        let session = attach.open(columns: 81, rows: 39, fitting: true)
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        writes.removeAll()

        // Server stays stuck at 81x33 while local viewport is 81x39.
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 33, activeScreen: .alternate), sequence: 1)
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        #expect(!writes.contains(.clearViewport))

        // Manual tap resync can fire again immediately.
        writes.removeAll()
        attach.forceResyncSize(reason: "tap")
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        #expect(!writes.contains(.clearViewport))
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func heightChangesDoNotRepeatTheResyncOfAWidthCmuxKeepsClamped() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: pane, sizeSettle: .milliseconds(5), write: { writes.append($0) }, release: {})
        attach.autoResyncDelay = .milliseconds(20)
        attach.autoResyncCooldown = .zero
        let session = attach.open(columns: 118, rows: 39, fitting: true)
        try await settles { writes.contains(.viewport(118, 39, take: true)) }
        writes.removeAll()

        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 39, activeScreen: .alternate), sequence: 1)
        try await settles { writes.contains(.viewport(118, 39, take: true)) }
        writes.removeAll()

        for (step, rows) in [17, 30, 24].enumerated() {
            session.resize(cols: 118, rows: rows)
            try await settles { writes.contains(.viewport(118, rows, take: false)) }
            attach.receive(
                CmuxGrid(surfaceID: pane, columns: 81, rows: rows, activeScreen: .alternate), sequence: step + 2)
            try await Task.sleep(for: .milliseconds(80))
        }
        #expect(!writes.contains { if case .viewport(_, _, take: true) = $0 { true } else { false } })
        #expect(!writes.contains(.clearViewport))

        // Another width is a new question, so it may resync once more.
        session.resize(cols: 100, rows: 17)
        try await settles { writes.contains(.viewport(100, 17, take: true)) }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func resizeDoesNotAutoResyncBeforeViewportIsAskedForNewSize() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: pane, sizeSettle: .milliseconds(80), write: { writes.append($0) }, release: {})
        attach.autoResyncDelay = .milliseconds(40)
        let session = attach.open(columns: 81, rows: 39, fitting: true)
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 39, activeScreen: .alternate), sequence: 1)
        writes.removeAll()

        // Local viewport changes before the 80ms settle fires; auto-resync (40ms) must NOT race ahead.
        session.resize(cols: 81, rows: 33)
        try await Task.sleep(for: .milliseconds(60))
        #expect(!writes.contains(.clearViewport))
        #expect(!writes.contains(.viewport(81, 33, take: false)))
        await session.end()
    }

    /// cmux presses Escape for an escape sequence given as input and types the
    /// rest as text, so none of these may go as its bytes.
    @Test(.timeLimit(.minutes(1)), arguments: [
        "\u{1B}OP", "\u{1B}OQ", "\u{1B}OR", "\u{1B}OS", "\u{1B}[15~", "\u{1B}[17~", "\u{1B}[18~", "\u{1B}[19~",
        "\u{1B}[20~", "\u{1B}[21~", "\u{1B}[23~", "\u{1B}[24~", "\u{1B}[2~",
        "\u{1B}[1;5H", "\u{1B}[1;2H", "\u{1B}[1;5F", "\u{1B}[1;2F", "\u{1B}[5;5~", "\u{1B}[6;3~",
        "\u{1B}.", "\u{1B}-", "\u{1B}1", "\u{1B}9", "\u{1B}\u{1F}",
    ])
    func aKeyCmuxCannotPressEndsTheViewWithNothingBehindItSent(bytes: String) async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        var output = session.output.makeAsyncIterator()
        await #expect(throws: CmuxPaneAttach.unpressableKey) {
            try await session.sendAcknowledged(Data(bytes.utf8))
        }
        do {
            _ = try await output.next()
            Issue.record("The ended view still supplied output")
        } catch let error as TransportError {
            #expect(error == CmuxPaneAttach.unpressableKey)
        }
        await #expect(throws: TerminalAttachInputError.sessionEnded) {
            try await session.sendAcknowledged(Data([0x0D]))
        }
        #expect(writes.isEmpty)
        await session.end()
    }

    /// What came before the key went as typed; nothing after it may run it.
    @Test(.timeLimit(.minutes(1))) func textAheadOfAKeyCmuxCannotPressArrivesAndNothingBehindIt() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        await #expect(throws: CmuxPaneAttach.unpressableKey) {
            try await session.sendAcknowledged(Data("ab\u{1B}OPcd\r".utf8))
        }
        #expect(writes == [.text("ab")])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("\u{1B}b", "alt-b"), ("\u{1B}E", "alt-shift-e"), ("\u{1B}[1;5D", "ctrl-left"), ("\u{1B}[1;2A", "shift-up"),
    ])
    func aModifiedKeyIsPressedByName(sent: String, key: String) async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        try await session.sendAcknowledged(Data(sent.utf8))
        #expect(writes == [.key(key)])
        await session.end()
    }

    /// cmux presses Ctrl+I and Ctrl+M as kitty sequences even to a legacy
    /// program, and names no key for Ctrl+/, Ctrl+_ or Ctrl+^. Each goes as its
    /// control byte.
    @Test(.timeLimit(.minutes(1)), arguments: [
        ("\u{1B}[105;5u", "\t"), ("\u{1B}[109;5u", "\r"), ("\u{1F}", "\u{1F}"), ("\u{1B}[47;5u", "\u{1F}"),
        ("\u{1B}[95;5u", "\u{1F}"), ("\u{1E}", "\u{1E}"), ("\u{1B}[94;5u", "\u{1E}"),
    ])
    func aControlKeyCmuxCannotPressByNameArrivesAsItsByte(sent: String, typed: String) async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { writes.append($0) }, release: {})
        let session = attach.open()
        try await session.sendAcknowledged(Data(sent.utf8))
        #expect(writes == [.text(typed)])
        await session.end()
    }

    @MainActor private final class Refusing {
        var isOn: Bool
        init(_ isOn: Bool) { self.isOn = isOn }
    }

    /// Waits for what the input queue and its retries write on their own.
    private struct SettleTimeout: Error {}

    private func settles(
        _ condition: () -> Bool, within limit: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("The condition did not hold within \(limit).", sourceLocation: sourceLocation)
                throw SettleTimeout()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test(.timeLimit(.minutes(1))) func aSizeHeldFromBeforeARefusedResizeIsStillGivenBack() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let refusesSizes = Refusing(false)
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { input in
            writes.append(input)
            if refusesSizes.isOn, case .viewport = input { throw TerminalAttachInputError.notSent }
        }, release: {})
        let session = attach.open(columns: 40, rows: 20)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.take() == .taken)
        refusesSizes.isOn = true
        session.resize(cols: 50, rows: 20)
        try await settles { writes.last == .viewport(50, 20) }
        ownership.viewerLeft()
        try await settles { writes.last == .clearViewport }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedClearIsAskedAgainUntilItIsAnswered() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        var refusals = 2
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { input in
            writes.append(input)
            if input == .clearViewport, refusals > 0 {
                refusals -= 1
                throw TerminalAttachInputError.notSent
            }
        }, release: {})
        let session = attach.open(columns: 40, rows: 20)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.take() == .taken)
        ownership.viewerLeft()
        try await settles { writes.filter { $0 == .clearViewport }.count == 3 }
        try await Task.sleep(for: .milliseconds(500))
        await session.end()
        #expect(writes.filter { $0 == .clearViewport }.count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func takingTheSizeAgainStopsAskingForAClear() async throws {
        var writes: [CmuxPaneAttach.Input] = []
        let refusesClears = Refusing(true)
        let attach = CmuxPaneAttach(surfaceID: UUID().uuidString, write: { input in
            writes.append(input)
            if refusesClears.isOn, input == .clearViewport { throw TerminalAttachInputError.notSent }
        }, release: {})
        let session = attach.open(columns: 40, rows: 20)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.take() == .taken)
        ownership.viewerLeft()
        try await settles { writes.contains(.clearViewport) }
        #expect(await ownership.take() == .taken)
        let asked = writes.count
        try await Task.sleep(for: .milliseconds(500))
        #expect(writes.count == asked)
        refusesClears.isOn = false
        await session.end()
        #expect(writes.last == .clearViewport)
    }

    @Test func viewportsAndInputStayWithTheirOwnAttach() async throws {
        let pane = UUID().uuidString
        var first: [CmuxPaneAttach.Input] = []
        var second: [CmuxPaneAttach.Input] = []
        let a = CmuxPaneAttach(surfaceID: pane, write: { first.append($0) }, release: {})
        let b = CmuxPaneAttach(surfaceID: pane, write: { second.append($0) }, release: {})
        let one = a.open(columns: 80, rows: 24)
        let two = b.open(columns: 80, rows: 24)
        let grid = CmuxGrid(surfaceID: pane, columns: 80, rows: 24, rowSpans: [.init(row: 0, column: 0, text: "shared")])
        a.receive(grid)
        b.receive(grid)
        var screenOne = one.output.makeAsyncIterator()
        var screenTwo = two.output.makeAsyncIterator()
        #expect(try await screenOne.next() == screenTwo.next())
        let firstSize = try #require(one.sizeOwnership)
        let secondSize = try #require(two.sizeOwnership)
        one.resize(cols: 40, rows: 20)
        #expect(await firstSize.take() == .taken)
        try await one.sendAcknowledged(Data([0x03]))
        two.resize(cols: 90, rows: 40)
        #expect(await secondSize.take() == .taken)
        try await two.sendAcknowledged(Data("界".utf8))
        await one.end()
        #expect(first == [.viewport(40, 20, take: true), .key("ctrl-c"), .clearViewport])
        #expect(second == [.viewport(90, 40, take: true), .text("界")])
        await two.end()
        #expect(second.last == .clearViewport)
    }
}

extension CmuxPaneAttachTests {
    @MainActor private final class Recorder {
        let pane = UUID().uuidString
        let tally = TerminalInputTally()
        var writes: [CmuxPaneAttach.Input] = []
        var answer: (CmuxPaneAttach.Input) throws -> Void = { _ in }

        func view(settle: Duration = CmuxPaneAttach.defaultSizeSettle) -> CmuxPaneAttach {
            CmuxPaneAttach(surfaceID: pane, sizeSettle: settle, write: { input in
                self.writes.append(input)
                try self.answer(input)
            }, release: {})
        }
    }

    /// Longer than a settle and its first retries, so what is not sent by now will not be.
    private func quiet() async throws {
        try await Task.sleep(for: .milliseconds(400))
    }

    @Test(.timeLimit(.minutes(1))) func aShownViewTakesTheSizeAsItOpensWithNoTap() async throws {
        let host = Recorder()
        let session = host.view().open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)
        #expect(await ownership.fit() == .taken)
        #expect(host.writes == [.viewport(40, 20, take: true)])
        let reports = try #require(session.sizeReports)
        var sizes = reports.makeAsyncIterator()
        let report = try #require(await sizes.next())
        #expect(report.owner == report.client)
        await session.end()
        #expect(host.writes == [.viewport(40, 20, take: true), .clearViewport])
    }

    /// Retained, prewarmed, or behind Chat: the Mac's pane keeps its size.
    @Test(.timeLimit(.minutes(1))) func aViewNotBeingViewedSizesNothingUntilItIsShown() async throws {
        let host = Recorder()
        let session = host.view().open(columns: 40, rows: 20)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == nil)
        session.resize(cols: 50, rows: 20)
        try await session.sendAcknowledged(Data("a".utf8))
        try await quiet()
        #expect(host.writes == [.text("a")])
        #expect(await ownership.fit() == .taken)
        #expect(host.writes == [.text("a"), .viewport(50, 20, take: true)])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func leavingWhileTheOpeningTakeIsStillQueuedGivesTheSizeBack() async throws {
        let host = Recorder()
        let session = host.view().open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        ownership.viewerLeft()
        try await settles { host.writes == [.viewport(40, 20, take: true), .clearViewport] }
        await session.end()
        #expect(host.writes.count == 2)
    }

    /// Rotation, the keyboard and the key bar report several grids in a row.
    @Test(.timeLimit(.minutes(1))) func aBurstOfGridsAsksForOnlyTheOneItSettlesOn() async throws {
        let host = Recorder()
        let session = host.view().open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)
        session.resize(cols: 80, rows: 12)
        session.resize(cols: 80, rows: 20)
        session.resize(cols: 40, rows: 30)
        try await settles { host.writes.count == 2 }
        try await quiet()
        #expect(host.writes == [.viewport(40, 20, take: true), .viewport(40, 30)])
        await session.end()
    }

    /// As the repaint nudge on return to the foreground does.
    @Test(.timeLimit(.minutes(1))) func aGridBackWhereItWasAsksForNothing() async throws {
        let host = Recorder()
        let session = host.view().open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)
        session.resize(cols: 39, rows: 20)
        session.resize(cols: 40, rows: 20)
        try await quiet()
        #expect(host.writes == [.viewport(40, 20, take: true)])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func leavingBeforeTheGridSettlesSendsNoSizeAfterTheClear() async throws {
        let host = Recorder()
        let session = host.view().open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)
        session.resize(cols: 50, rows: 20)
        ownership.viewerLeft()
        try await quiet()
        #expect(host.writes == [.viewport(40, 20, take: true), .clearViewport])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func afterAnotherViewerTakesTheSizeNothingResizesUntilATake() async throws {
        let host = Recorder()
        let attach = host.view()
        let session = attach.open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)
        attach.lostSize()
        session.resize(cols: 42, rows: 21)
        try await session.sendAcknowledged(Data("a".utf8))
        try await quiet()
        #expect(host.writes == [.viewport(40, 20, take: true), .text("a")])
        #expect(await ownership.take() == .taken)
        #expect(host.writes.last == .viewport(42, 21, take: true))
        await session.end()
        #expect(host.writes.last == .clearViewport)
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedOpeningTakeIsNotMadeAgain() async throws {
        let host = Recorder()
        host.answer = { input in
            if case .viewport = input { throw TerminalAttachInputError.notSent }
        }
        let session = host.view().open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .refused)
        session.resize(cols: 50, rows: 20)
        try await quiet()
        #expect(host.writes == [.viewport(40, 20, take: true)])
        await session.end()
    }

    /// The Host may have applied it, so it is cleared on leaving, and nothing
    /// asks for another size on its own.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aTakeWhoseAnswerIsLostStopsClaimingTheSize(asItOpened: Bool) async throws {
        let host = Recorder()
        host.answer = { input in
            if case .viewport = input { throw TransportError.timedOut }
        }
        let session = host.view().open(columns: 40, rows: 20, fitting: asItOpened)
        let ownership = try #require(session.sizeOwnership)
        if asItOpened {
            #expect(await ownership.opened() == .unknown)
        } else {
            #expect(await ownership.fit() == .unknown)
        }
        session.resize(cols: 50, rows: 20)
        try await quiet()
        #expect(host.writes == [.viewport(40, 20, take: true)])
        let reports = try #require(session.sizeReports)
        var sizes = reports.makeAsyncIterator()
        let report = try #require(await sizes.next())
        #expect(report.owner != report.client)
        ownership.viewerLeft()
        try await settles { host.writes == [.viewport(40, 20, take: true), .clearViewport] }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aNewGridTheHostRefusesForNowIsAskedAgain() async throws {
        let host = Recorder()
        var refusals = 2
        host.answer = { input in
            if input == .viewport(50, 20), refusals > 0 {
                refusals -= 1
                throw TerminalAttachInputError.notSent
            }
        }
        let session = host.view(settle: .milliseconds(20)).open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)
        session.resize(cols: 50, rows: 20)
        try await settles { host.writes.filter { $0 == .viewport(50, 20) }.count == 3 }
        try await quiet()
        #expect(host.writes.filter { $0 == .viewport(50, 20) }.count == 3)
        ownership.viewerLeft()
        try await settles { host.writes.last == .clearViewport }
        await session.end()
    }

    /// Another phone took the size, and the Host says so where the view resizes.
    @Test(.timeLimit(.minutes(1))) func aResizeFromAViewThatLostTheSizeIsNotRepeated() async throws {
        let host = Recorder()
        host.answer = { input in
            if input == .viewport(50, 20) { throw CmuxPaneAttach.SizeLost() }
        }
        let session = host.view(settle: .milliseconds(20)).open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)
        session.resize(cols: 50, rows: 20)
        try await settles { host.writes.count == 2 }
        try await quiet()
        let reports = try #require(session.sizeReports)
        var sizes = reports.makeAsyncIterator()
        let report = try #require(await sizes.next())
        #expect(report.owner != report.client && report.takenAway == 1)
        ownership.viewerLeft()
        try await quiet()
        #expect(host.writes == [.viewport(40, 20, take: true), .viewport(50, 20)])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aNewGridWhoseAnswerIsLostEndsTheView() async throws {
        let host = Recorder()
        host.answer = { input in
            if input == .viewport(50, 20) { throw TransportError.timedOut }
        }
        let session = host.view().open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)
        var output = session.output.makeAsyncIterator()
        session.resize(cols: 50, rows: 20)
        do {
            _ = try await output.next()
            Issue.record("The view stayed open on a size that may or may not have landed")
        } catch TransportError.timedOut {}
        await session.end()
    }

    /// The Mac's pane cannot grow to a larger phone, and the view clips or pads.
    @Test(.timeLimit(.minutes(1))) func aPaneThatCannotMatchTheViewsGridShowsNoNotice() async throws {
        let host = Recorder()
        let attach = host.view()
        let session = attach.open(columns: 40, rows: 20, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)
        attach.receive(CmuxGrid(surfaceID: host.pane, columns: 30, rows: 10, rowSpans: []))
        let reports = try #require(session.sizeReports)
        var sizes = reports.makeAsyncIterator()
        let report = try #require(await sizes.next())
        #expect(report.server == .init(columns: 30, rows: 10))
        #expect(!report.isSetElsewhere)
        await session.end()
    }
}

extension CmuxPaneAttachTests {
    /// The shapes of bytes the terminal view can write for a key.
    enum ByteForm: CaseIterable {
        case single, kitty, kittyAlternates, modifyOtherKeys, numbered, lettered

        private static let codes: [Int] = Array(0...0x24F) + [0x370, 0x410, 0x3042, 0xFF01, 0x1F600]
        private static let held: ClosedRange<Int> = 1...16

        private static func csi(_ body: String) -> [UInt8] { Array("\u{1B}[\(body)".utf8) }

        private static func singles(_ byte: UInt8) -> [[UInt8]] {
            [[byte], [0x1B, byte], [0x1B, 0x1B, byte], [0x1B, 0x4F, byte], [0x1B, 0x1B, 0x4F, byte]]
        }

        private static func alternates(_ code: Int, _ held: Int) -> [[UInt8]] {
            [csi("\(code):27;\(held)u"), csi("\(code):31;\(held)u"), csi("\(code):65;\(held)u"),
             csi("\(code);\(held);27u")]
        }

        private static func numbers(_ number: Int, _ held: Int) -> [[UInt8]] {
            let modified = csi("\(number);\(held)~")
            return [modified, csi("\(number)~"), [0x1B] + modified]
        }

        private static func letters(_ letter: UInt8, _ held: Int) -> [[UInt8]] {
            [csi("1;\(held)") + [letter], csi("") + [letter]]
        }

        var chunks: [[UInt8]] {
            switch self {
            case .single:
                return (UInt8.min...UInt8.max).flatMap { Self.singles($0) }
            case .kitty:
                return Self.held.flatMap { held in Self.codes.map { Self.csi("\($0);\(held)u") } }
            case .kittyAlternates:
                return Self.held.flatMap { held in (0..<128).flatMap { Self.alternates($0, held) } }
            case .modifyOtherKeys:
                return Self.held.flatMap { held in Self.codes.map { Self.csi("27;\(held);\($0)~") } }
            case .numbered:
                return Self.held.flatMap { held in (0...40).flatMap { Self.numbers($0, held) } }
            case .lettered:
                return Self.held.flatMap { held in (UInt8(0x40)...UInt8(0x7E)).flatMap { Self.letters($0, held) } }
            }
        }
    }

    /// cmux presses Escape for input text that holds one and types what follows,
    /// so no key and no run of text may carry it.
    @Test(arguments: ByteForm.allCases)
    func noKeyTheTerminalWritesGoesToCmuxAsTextHoldingEscape(form: ByteForm) {
        var keysAsText: Set<String> = []
        var holdingEscape: [String] = []
        for chunk in form.chunks {
            for item in TmuxKeyReader.read(Data(chunk)) {
                switch item {
                case .text(let text):
                    if text.unicodeScalars.contains("\u{1B}") { holdingEscape.append("text from \(chunk)") }
                case .key(let key):
                    let name = CmuxPaneAttach.keyName(key.name)
                    guard case .text(let text)? = CmuxPaneAttach.Input.keystroke(name) else { continue }
                    keysAsText.insert(name)
                    if text.unicodeScalars.contains("\u{1B}") { holdingEscape.append(name) }
                case .paste, .reports:
                    continue
                }
            }
        }
        #expect(holdingEscape.isEmpty)
        #expect(keysAsText.isSubset(of: ["ctrl-i", "ctrl-m", "ctrl-_", "ctrl-/", "ctrl-^"]))
    }
}

extension CmuxPaneAttachTests {
    /// A pane that takes the wheel, its view, and a clock the test moves.
    @MainActor private final class Wheel {
        let pane = UUID().uuidString
        let tally = TerminalInputTally()
        var writes: [CmuxPaneAttach.Input] = []
        var now = ContinuousClock.now
        var hold: ScriptedTransportCallGate?
        var refusesScrolls = false
        /// What the Host answers each scroll with; nil answers with nothing.
        var receipt: (@MainActor (Int) -> CmuxReply?)?
        /// Holds a scroll before it may be sent, as another write holds the pane's turn.
        var turn: ScriptedTransportCallGate?
        /// Holds a scroll that was admitted, as the connection's own write queue does; withdrawing it ends the wait.
        var connectionHeld = false
        private(set) var attach: CmuxPaneAttach?

        var scrolls: [CmuxPaneAttach.Input] {
            moves.filter { if case .scroll = $0 { true } else { false } }
        }

        private func record(_ input: CmuxPaneAttach.Input) async throws {
            writes.append(input)
            if case .scroll = input, self.refusesScrolls { throw TerminalAttachInputError.notSent }
            if let gate = self.hold {
                self.hold = nil
                await gate.waitUntilOpen()
            }
        }

        /// The writes, each scroll without the instant it must leave by.
        var moves: [CmuxPaneAttach.Input] {
            writes.map { input in
                guard case .scroll(let lines, let column, let row, _) = input else { return input }
                return .scroll(lines: lines, column: column, row: row)
            }
        }

        /// A view that has read the pane's first screen, unless `reading` is false.
        func open(
            columns: Int = 80, rows: Int = 24, paneColumns: Int = 80, paneRows: Int = 24,
            screen: CmuxGrid.Screen = .alternate, mouse: Bool = true, reading: Bool = true
        ) async throws -> TerminalAttachSession {
            let attach = CmuxPaneAttach(surfaceID: pane, tally: tally, now: { self.now }, write: { input in
                try await self.record(input)
            }, scroll: { input, withdrawal in
                await self.turn?.waitUntilOpen()
                guard !withdrawal.isCancelled else { throw TerminalAttachInputError.notSent }
                let deadline = ContinuousClock.now + .seconds(10)
                while self.connectionHeld, !withdrawal.isCancelled {
                    guard ContinuousClock.now < deadline else {
                        Issue.record("The held connection was never released or withdrawn within 10 seconds.")
                        throw SettleTimeout()
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard !withdrawal.isCancelled else { throw TerminalAttachInputError.notSent }
                try await self.record(input)
                return self.receipt?(self.scrolls.count)
            }, release: {})
            self.attach = attach
            let session = attach.open(columns: columns, rows: rows)
            paint(columns: paneColumns, rows: paneRows, screen: screen, mouse: mouse)
            if reading {
                var output = session.output.makeAsyncIterator()
                _ = try await output.next()
            }
            return session
        }

        func paint(
            columns: Int = 80, rows: Int = 24, screen: CmuxGrid.Screen = .alternate, mouse: Bool,
            cursorRow: Int? = nil, lines: [String] = [], sequence: Int = 0
        ) {
            attach?.receive(CmuxGrid(
                surfaceID: pane, columns: columns, rows: rows, activeScreen: screen,
                cursor: cursorRow.map { .init(row: $0, column: 0) },
                modes: mouse ? [.init(code: 1000, on: true)] : [],
                rowSpans: lines.enumerated().map { .init(row: $0.offset, column: 0, text: $0.element) }),
                sequence: sequence)
        }

        /// Text rows `first..<first + 8`, as a screen that scrolled to show them.
        func paintWindow(from first: Int, sequence: Int) {
            paint(rows: 8, mouse: true, lines: (first..<first + 8).map { "line \($0)" }, sequence: sequence)
        }
    }

    /// `count` SGR reports of one button at the 1-based cell.
    private func reports(_ button: Int, _ count: Int, column: Int = 8, row: Int = 5, final: String = "M") -> Data {
        Data(String(repeating: "\u{1B}[<\(button);\(column);\(row)\(final)", count: count).utf8)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [(64, 1), (65, -1)])
    func threeWheelNotchesScrollThePaneOneLineAtTheirCell(button: Int, lines: Int) async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(button, 2))
        try await quiet()
        #expect(wheel.writes.isEmpty)
        try await session.sendAcknowledged(reports(button, 1))
        try await settles { wheel.moves == [.scroll(lines: lines, column: 7, row: 4)] }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func theOlderMouseReportScrollsToo() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        let notch: [UInt8] = [0x1B, 0x5B, 0x4D, 64 + 32, 8 + 32, 5 + 32]
        try await session.sendAcknowledged(Data(notch + notch + notch))
        try await settles { wheel.moves == [.scroll(lines: 1, column: 7, row: 4)] }
        await session.end()
    }

    /// Only an actual local tap can click. Raw mouse reports from the emulator cannot.
    @Test(.timeLimit(.minutes(1))) func clicksAndMotionSendNothing() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(0, 3))
        try await session.sendAcknowledged(reports(0, 3, final: "m"))
        try await session.sendAcknowledged(reports(32, 3))
        try await quiet()
        #expect(wheel.writes.isEmpty)
        await session.end()
    }

    /// Without mouse tracking cmux turns the wheel into arrow keys, and on a
    /// primary screen it may move the Mac's view.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (CmuxGrid.Screen.primary, false), (.primary, true), (.alternate, false),
    ])
    func onlyAnAlternateScreenThatTracksTheMouseIsScrolled(screen: CmuxGrid.Screen, mouse: Bool) async throws {
        let wheel = Wheel()
        let session = try await wheel.open(screen: screen, mouse: mouse)
        try await session.sendAcknowledged(reports(64, 6))
        try await quiet()
        #expect(wheel.writes.isEmpty)
        await session.end()
    }

    /// The terminal view turns a scroll on an alternate screen into arrow keys.
    @Test(.timeLimit(.minutes(1))) func aScrollGestureTypesNoArrowKey() async throws {
        let wheel = Wheel()
        let session = try await wheel.open(mouse: false)
        session.scroll(Data("\u{1B}[A".utf8), rows: 3)
        try await quiet()
        #expect(wheel.writes.isEmpty)
        try await session.sendAcknowledged(Data("\u{1B}[A".utf8))
        #expect(wheel.writes == [.key("up")])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aScrollGestureOverMouseTrackingScrollsThePane() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        session.scroll(reports(64, 1), rows: 3)
        try await settles { wheel.moves == [.scroll(lines: 1, column: 7, row: 4)] }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aScrollWaitingWhenTrackingGoesOffIsNeverSent() async throws {
        let wheel = Wheel()
        let gate = ScriptedTransportCallGate()
        wheel.hold = gate
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        await gate.waitForEntry()
        try await session.sendAcknowledged(reports(64, 3))
        wheel.paint(mouse: false)
        await gate.open()
        try await quiet()
        #expect(wheel.moves == [.scroll(lines: 1, column: 7, row: 4)])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aClippedViewScrollsAtThePanesOwnCell() async throws {
        let wheel = Wheel()
        // The view keeps the pane's bottom 20 rows of 40.
        let session = try await wheel.open(columns: 40, rows: 20, paneColumns: 80, paneRows: 40)
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.moves == [.scroll(lines: 1, column: 7, row: 24)] }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func nativeScrollTargetsExplicitViewportRowOffsetByShownTop() async throws {
        let wheel = Wheel()
        // Clipped view keeps the bottom 20 rows of 40 (shown.top == 20).
        let session = try await wheel.open(columns: 40, rows: 20, paneColumns: 80, paneRows: 40)
        wheel.attach?.requestNativeScroll(older: true, lines: 1, viewportRow: 3)
        try await settles { wheel.moves == [.scroll(lines: 1, column: 40, row: 23)] }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aCellBesideASmallerPaneScrollsAtItsEdge() async throws {
        let wheel = Wheel()
        let session = try await wheel.open(columns: 40, rows: 20, paneColumns: 30, paneRows: 10)
        try await session.sendAcknowledged(reports(64, 3, column: 35, row: 15))
        try await settles { wheel.moves == [.scroll(lines: 1, column: 29, row: 9)] }
        await session.end()
    }

    /// Every unit is one line, so no command moves more than a finger did.
    @Test(.timeLimit(.minutes(1))) func aBurstGoesOutAsSingleLinesBehindTheGap() async throws {
        let wheel = Wheel()
        let gate = ScriptedTransportCallGate()
        wheel.hold = gate
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        await gate.waitForEntry()
        try await session.sendAcknowledged(reports(64, 4))
        await gate.open()
        try await quiet()
        #expect(wheel.moves == [.scroll(lines: 1, column: 7, row: 4)], "the 16 ms gap has not passed")
        wheel.now += .milliseconds(20)
        try await settles { wheel.writes.count == 2 }
        #expect(wheel.moves == [.scroll(lines: 1, column: 7, row: 4), .scroll(lines: 1, column: 7, row: 4)])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func twoUnitsAreOutAtMostUntilAGridCreditsTheOldest() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(afterSeq: 1) }
        let session = try await wheel.open()
        wheel.paintWindow(from: 10, sequence: 1)
        try await session.sendAcknowledged(reports(64, 12))
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .milliseconds(20)
        try await settles { wheel.scrolls.count == 2 }
        wheel.now += .milliseconds(20)
        try await quiet()
        #expect(wheel.scrolls.count == 2, "two units wait for a grid")
        wheel.paintWindow(from: 9, sequence: 2)
        wheel.now += .milliseconds(20)
        try await settles { wheel.scrolls.count == 3 }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aGridNoNewerThanTheReplysFenceCreditsNothing() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(afterSeq: 5) }
        let session = try await wheel.open()
        wheel.paintWindow(from: 10, sequence: 4)
        try await session.sendAcknowledged(reports(64, 12))
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .milliseconds(20)
        try await settles { wheel.scrolls.count == 2 }
        wheel.paintWindow(from: 9, sequence: 5)
        wheel.now += .milliseconds(20)
        try await quiet()
        #expect(wheel.scrolls.count == 2)
        await session.end()
    }

    /// Two units move rows in one screen: both are seen, and neither is sent again.
    @Test(.timeLimit(.minutes(1))) func oneGridShowingTwoUnitsCreditsBoth() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(afterSeq: 1) }
        let session = try await wheel.open()
        wheel.paintWindow(from: 10, sequence: 1)
        try await session.sendAcknowledged(reports(64, 6))
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .milliseconds(20)
        try await settles { wheel.scrolls.count == 2 }
        wheel.paintWindow(from: 4, sequence: 2)
        wheel.now += .milliseconds(900)
        try await quiet()
        #expect(wheel.scrolls.count == 2)
        await session.end()
    }

    /// A screen can come before the answer that says which screens could show the unit.
    @Test(.timeLimit(.minutes(1))) func aGridThatBeatsTheReplyStillCreditsTheUnit() async throws {
        let wheel = Wheel()
        let gate = ScriptedTransportCallGate()
        wheel.receipt = { _ in CmuxReply(afterSeq: 1) }
        wheel.hold = gate
        let session = try await wheel.open()
        wheel.paintWindow(from: 10, sequence: 1)
        try await session.sendAcknowledged(reports(64, 3))
        await gate.waitForEntry()
        wheel.paintWindow(from: 8, sequence: 2)
        await gate.open()
        try await quiet()
        wheel.now += .milliseconds(900)
        try await quiet()
        #expect(wheel.scrolls.count == 1)
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func anUnseenUnitIsWrittenOffAndTriedOnceMoreOnlyOnFreshTravel() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(afterSeq: 1) }
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .milliseconds(900)
        try await quiet()
        #expect(wheel.scrolls.count == 1, "no new finger travel, no second attempt")
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.scrolls.count == 2 }
        wheel.now += .milliseconds(900)
        try await quiet()
        try await session.sendAcknowledged(reports(64, 3))
        try await quiet()
        #expect(wheel.scrolls.count == 2, "two attempts at one target are all it gets")
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aGridOfAnotherShapeCreditsNothing() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(afterSeq: 1) }
        let session = try await wheel.open()
        wheel.paintWindow(from: 10, sequence: 1)
        try await session.sendAcknowledged(reports(64, 12))
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .milliseconds(20)
        try await settles { wheel.scrolls.count == 2 }
        wheel.paint(columns: 79, rows: 8, mouse: true, lines: (9..<17).map { "line \($0)" }, sequence: 2)
        wheel.now += .milliseconds(20)
        try await quiet()
        #expect(wheel.scrolls.count == 2, "a resized screen shows no scroll")
        await session.end()
    }

    @Test func rowTextsKeepTheColumnGapsBetweenSpans() {
        func grid(_ spans: [CmuxGrid.Span]) -> CmuxGrid {
            CmuxGrid(surfaceID: "s", columns: 10, rows: 1, activeScreen: .alternate, modes: [], rowSpans: spans)
        }
        let joined = grid([.init(row: 0, column: 0, text: "ab")])
        let gapped = grid([.init(row: 0, column: 0, text: "a"), .init(row: 0, column: 2, text: "b")])
        #expect(joined.rowTexts != gapped.rowTexts)
        #expect(gapped.rowTexts == ["a b"])
    }

    @Test(.timeLimit(.minutes(1))) func aUnitWaitingBehindAnotherWriteIsDroppedWhenTheDragIsCancelled() async throws {
        let wheel = Wheel()
        let gate = ScriptedTransportCallGate()
        wheel.turn = gate
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        await gate.waitForEntry()
        session.beginScrollDrag()
        try await session.sendAcknowledged(reports(64, 1))
        await gate.open()
        try await quiet()
        #expect(wheel.writes.isEmpty)
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aUnitWaitingBehindAnotherWriteIsDroppedWhenTheFingerReverses() async throws {
        let wheel = Wheel()
        let gate = ScriptedTransportCallGate()
        wheel.turn = gate
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        await gate.waitForEntry()
        try await session.sendAcknowledged(reports(65, 6))
        await gate.open()
        try await quiet()
        #expect(wheel.writes.isEmpty)
        await session.end()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aUnitAdmittedAtThePaneIsWithdrawnOnTheConnectionWhenTheFingerLeavesIt(newDrag: Bool) async throws {
        let wheel = Wheel()
        wheel.connectionHeld = true
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        try await quiet()
        if newDrag {
            session.beginScrollDrag()
            try await session.sendAcknowledged(reports(64, 1))
        } else {
            try await session.sendAcknowledged(reports(65, 6))
        }
        wheel.connectionHeld = false
        try await quiet()
        #expect(wheel.writes.isEmpty, "the withdrawn unit never went out")
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aQueuedStopHoldsThroughAPauseInTheSameDrag() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(queued: true, afterSeq: 1) }
        let session = try await wheel.open()
        session.beginScrollDrag()
        session.scroll(reports(64, 3), rows: 3)
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .seconds(2)
        session.scroll(reports(64, 6), rows: 3)
        try await quiet()
        #expect(wheel.scrolls.count == 1, "the finger is still down, so the stop stands")
        await session.end()
    }

    /// Momentum has no begin, so the stop stands through it; a native pointer scroll
    /// gesture begins like a drag, which starts the next touch.
    @Test(.timeLimit(.minutes(1))) func aPointerGestureBeginEndsAStopThatMomentumKept() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(queued: true, afterSeq: 1) }
        let session = try await wheel.open()
        session.beginScrollDrag()
        session.scroll(reports(64, 3), rows: 3)
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .seconds(3)
        session.scroll(reports(64, 6), rows: 3)
        try await quiet()
        #expect(wheel.scrolls.count == 1, "momentum after the lift keeps the stop")
        session.beginScrollDrag()
        wheel.now += .milliseconds(20)
        session.scroll(reports(64, 3), rows: 3)
        try await settles { wheel.scrolls.count == 2 }
        await session.end()
    }

    /// A pointer wheel after a touch drag and its momentum is its own input.
    @Test(.timeLimit(.minutes(1))) func aPointerWheelAfterAQueuedDragIsANewTouchOnceIdle() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(queued: true, afterSeq: 1) }
        let session = try await wheel.open()
        session.beginScrollDrag()
        session.scroll(reports(64, 3), rows: 3)
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .seconds(3)
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.scrolls.count == 2 }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aQueuedStopEndsWithTheIdleGapWhenNoDragEverBegan() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(queued: true, afterSeq: 1) }
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .seconds(2)
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.scrolls.count == 2 }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aQueuedStopSurvivesTheFingerMovingToAnotherCell() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(queued: true, afterSeq: 1) }
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .milliseconds(20)
        try await session.sendAcknowledged(reports(64, 6, column: 12))
        try await quiet()
        #expect(wheel.scrolls.count == 1)
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aQueuedReplyEndsTheGestureAndANewDragStartsItAgain() async throws {
        let wheel = Wheel()
        wheel.receipt = { _ in CmuxReply(queued: true, afterSeq: 1) }
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 12))
        try await settles { wheel.scrolls.count == 1 }
        wheel.now += .milliseconds(20)
        try await quiet()
        #expect(wheel.scrolls.count == 1)
        session.beginScrollDrag()
        wheel.now += .milliseconds(20)
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.scrolls.count == 2 }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aScrollThatWaitedTooLongIsDropped() async throws {
        let wheel = Wheel()
        let gate = ScriptedTransportCallGate()
        wheel.hold = gate
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        await gate.waitForEntry()
        try await session.sendAcknowledged(reports(64, 3))
        wheel.now += .milliseconds(300)
        await gate.open()
        try await quiet()
        #expect(wheel.moves == [.scroll(lines: 1, column: 7, row: 4)])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aSlowDragAddsUpAndAFingerLiftedStartsOver() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        for _ in 0..<3 {
            wheel.now += .milliseconds(500)
            try await session.sendAcknowledged(reports(64, 1))
        }
        try await settles { wheel.writes.count == 1 }
        try await session.sendAcknowledged(reports(64, 2))
        wheel.now += .seconds(2)
        try await session.sendAcknowledged(reports(64, 1))
        try await quiet()
        #expect(wheel.writes.count == 1)
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func typingAndLeavingDropWhatTheWheelLeft() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 2))
        try await session.sendAcknowledged(Data("a".utf8))
        try await session.sendAcknowledged(reports(64, 2))
        let ownership = try #require(session.sizeOwnership)
        ownership.viewerLeft()
        try await session.sendAcknowledged(reports(64, 1))
        try await quiet()
        #expect(wheel.writes == [.text("a")])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedScrollLeavesTheViewOpen() async throws {
        let wheel = Wheel()
        wheel.refusesScrolls = true
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.writes.count == 1 }
        try await session.sendAcknowledged(Data("a".utf8))
        #expect(wheel.writes.last == .text("a"))
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aLaterNotchNeitherRevivesNorMovesAnExpiredScroll() async throws {
        let wheel = Wheel()
        let gate = ScriptedTransportCallGate()
        wheel.hold = gate
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 3))
        await gate.waitForEntry()
        try await session.sendAcknowledged(reports(64, 6))
        wheel.now += .milliseconds(300)
        try await session.sendAcknowledged(reports(64, 1, column: 9))
        await gate.open()
        try await quiet()
        #expect(wheel.moves == [.scroll(lines: 1, column: 7, row: 4)])
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func notchesAtAnotherCellDoNotJoin() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 2))
        try await session.sendAcknowledged(reports(64, 1, column: 9))
        try await quiet()
        #expect(wheel.writes.isEmpty)
        try await session.sendAcknowledged(reports(64, 2, column: 9))
        try await settles { wheel.moves == [.scroll(lines: 1, column: 8, row: 4)] }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func aUnitMustLeaveSoonAfterItIsDispatched() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        let start = wheel.now
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.writes.count == 1 }
        #expect(wheel.writes == [.scroll(lines: 1, column: 7, row: 4, sendBy: start + .milliseconds(200))])
        await session.end()
    }

    /// A newer screen may be waiting for the renderer; the finger is on this one.
    @Test(.timeLimit(.minutes(1))) func aWheelLandsOnTheRowTheViewIsShowing() async throws {
        let wheel = Wheel()
        // The view keeps the pane's bottom 20 rows of 40.
        let session = try await wheel.open(columns: 40, rows: 20, paneColumns: 80, paneRows: 40)
        wheel.paint(columns: 80, rows: 40, mouse: true, cursorRow: 0)
        try await session.sendAcknowledged(reports(64, 3))
        try await settles { wheel.moves == [.scroll(lines: 1, column: 7, row: 24)] }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func nothingScrollsBeforeTheViewShowsAScreen() async throws {
        let wheel = Wheel()
        let session = try await wheel.open(reading: false)
        try await session.sendAcknowledged(reports(64, 3))
        try await quiet()
        #expect(wheel.writes.isEmpty)
        await session.end()
    }
}

extension CmuxPaneAttachTests {
    @Test(.timeLimit(.minutes(1))) func aNewDragStartsItsNotchesOver() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        try await session.sendAcknowledged(reports(64, 2))
        session.beginScrollDrag()
        try await session.sendAcknowledged(reports(64, 1))
        try await quiet()
        #expect(wheel.writes.isEmpty)
        try await session.sendAcknowledged(reports(64, 2))
        try await settles { wheel.moves == [.scroll(lines: 1, column: 7, row: 4)] }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func mismatchedServerGridAfterResizeRetriesViewportUntilConverged() async throws {
        let host = Recorder()
        let attach = host.view(settle: .milliseconds(15))
        let session = attach.open(columns: 40, rows: 12, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)

        // Keyboard goes down: local terminal expands from 12 rows to 34 rows.
        session.resize(cols: 40, rows: 34)
        try await settles { host.writes == [.viewport(40, 12, take: true), .viewport(40, 34)] }

        // Server delivers a stale 40x12 grid while cmux's governor or size policy hasn't caught up.
        attach.receive(CmuxGrid(surfaceID: host.pane, columns: 40, rows: 12), sequence: 1)
        try await settles { host.writes.filter { $0 == .viewport(40, 34) }.count == 2 }

        // Server converges to 40x34: no further viewport retries should fire.
        attach.receive(CmuxGrid(surfaceID: host.pane, columns: 40, rows: 34), sequence: 2)
        try await Task.sleep(for: .milliseconds(120))
        #expect(host.writes.filter { $0 == .viewport(40, 34) }.count == 2)
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func initialZeroSequenceMismatchAndPreExistingMismatchOnClaimBothConverge() async throws {
        // Case 1: initial sequence == 0 snapshot disagrees with claimed size (idle prompt).
        let host1 = Recorder()
        let attach1 = host1.view(settle: .milliseconds(15))
        let session1 = attach1.open(columns: 80, rows: 42, fitting: true)
        let own1 = try #require(session1.sizeOwnership)
        #expect(await own1.opened() == .taken)
        attach1.receive(CmuxGrid(surfaceID: host1.pane, columns: 80, rows: 20), sequence: 0)
        try await settles { host1.writes.contains(.viewport(80, 42)) }
        attach1.receive(CmuxGrid(surfaceID: host1.pane, columns: 80, rows: 42), sequence: 1)
        await session1.end()

        // Case 2: hidden attach already holds a 80x20 server grid before becoming visible and claiming 80x42.
        let host2 = Recorder()
        let attach2 = host2.view(settle: .milliseconds(15))
        let session2 = attach2.open(columns: 80, rows: 42, fitting: false)
        let own2 = try #require(session2.sizeOwnership)
        attach2.receive(CmuxGrid(surfaceID: host2.pane, columns: 80, rows: 20), sequence: 1)
        #expect(await own2.fit() == .taken)
        try await settles { host2.writes.contains(.viewport(80, 42)) }
        attach2.receive(CmuxGrid(surfaceID: host2.pane, columns: 80, rows: 42), sequence: 2)
        await session2.end()
    }

    @Test(.timeLimit(.minutes(1))) func mismatchedServerGridRetriesPastThreeAttemptsAndResetsOnServerProgress() async throws {
        let host = Recorder()
        let attach = host.view(settle: .milliseconds(5))
        let session = attach.open(columns: 110, rows: 56, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)

        // Initial 80x56 grid from Mac while omp is waiting on cmux's governor: retry 4 times at 80x56.
        for seq in 1...4 {
            attach.receive(CmuxGrid(surfaceID: host.pane, columns: 80, rows: 56), sequence: seq)
            try await settles { host.writes.filter { $0 == .viewport(110, 56) }.count == seq }
        }

        // Server makes intermediate progress (96x56), which resets the retry budget so further retries continue.
        for step in 1...5 {
            let seq = 4 + step
            attach.receive(CmuxGrid(surfaceID: host.pane, columns: 96, rows: 56), sequence: seq)
            try await settles { host.writes.filter { $0 == .viewport(110, 56) }.count == seq }
        }

        // Server finally converges to 110x56: retries stop cleanly.
        let countBeforeConverge = host.writes.filter { $0 == .viewport(110, 56) }.count
        attach.receive(CmuxGrid(surfaceID: host.pane, columns: 110, rows: 56), sequence: 10)
        try await Task.sleep(for: .milliseconds(100))
        #expect(host.writes.filter { $0 == .viewport(110, 56) }.count == countBeforeConverge)
        await session.end()
    }

    /// The Host loop nudges a pane and cmux takes the size, drops it, and takes
    /// it again. Every one of those grids used to give this view its asks back.
    @Test(.timeLimit(.minutes(1))) func aServerThatKeepsFlappingIsAskedABoundedNumberOfTimes() async throws {
        let pane = UUID().uuidString
        var asks = 0
        var clock = ContinuousClock.now
        let attach = CmuxPaneAttach(
            surfaceID: pane, sizeSettle: .milliseconds(1), now: { clock },
            write: { if case .viewport(81, 39, _) = $0 { asks += 1 } }, release: {})
        attach.autoResyncDelay = .milliseconds(1)
        attach.autoResyncCooldown = .zero
        let session = attach.open(columns: 81, rows: 39, fitting: true)
        try await settles { asks >= 1 }

        var sequence = 0
        func flap(_ rounds: Int) async throws -> Int {
            let before = asks
            for _ in 0..<rounds {
                for rows in [39, 33] {
                    sequence += 1
                    attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: rows), sequence: sequence)
                }
                try await Task.sleep(for: .milliseconds(8))
            }
            return asks - before
        }
        #expect(try await flap(120) <= 24)
        #expect(try await flap(30) == 0, "the budget is spent for good")

        attach.forceResyncSize(reason: "tap")
        #expect(try await flap(10) > 0, "a tap starts over")
        _ = try await flap(120)
        #expect(try await flap(10) == 0)

        sequence += 1
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 39), sequence: sequence)
        clock += .milliseconds(29_900)
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 33), sequence: sequence)
        clock += .milliseconds(200)
        #expect(try await flap(10) == 0, "the size was lost before it had held for 30 seconds")

        sequence += 1
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 39), sequence: sequence)
        clock += .seconds(30)
        sequence += 1
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 33), sequence: sequence)
        let held = asks
        try await settles { asks > held }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func backgroundViewportConvergenceErrorDoesNotKillLiveSession() async throws {
        let host = Recorder()
        var retryCalls = 0
        host.answer = { input in
            if input == .viewport(80, 42) {
                retryCalls += 1
                throw TransportError.timedOut
            }
        }
        let attach = host.view(settle: .milliseconds(10))
        let session = attach.open(columns: 80, rows: 42, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        #expect(await ownership.opened() == .taken)

        // Mismatched grid triggers a background convergence retry which throws TransportError.timedOut.
        // That background retry must NOT terminate the live session.
        attach.receive(CmuxGrid(surfaceID: host.pane, columns: 80, rows: 20), sequence: 1)
        try await settles { retryCalls >= 1 }
        try await Task.sleep(for: .milliseconds(60))

        // Session is still alive and accepts typed input cleanly.
        try await session.sendAcknowledged(Data("a".utf8))
        try await settles { host.writes.contains(.text("a")) }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func invalidateScreenInputDropsPendingWheelScroll() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        // Queue 2 scroll notches (below the 3-notch send threshold) so wheel state is pending.
        try await session.sendAcknowledged(reports(64, 2))
        try await quiet()
        #expect(wheel.writes.isEmpty)

        // Composer input invalidates screen input, which must cancel/clear pending wheel state.
        try #require(wheel.attach).invalidateScreenInput()

        // One more notch alone must NOT flush the cleared earlier 2 notches.
        try await session.sendAcknowledged(reports(64, 1))
        try await quiet()
        #expect(wheel.writes.isEmpty)
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func wheelScrollDoesNotBumpLocalWritesOrPendingInput() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        let attach = try #require(wheel.attach)
        #expect(wheel.tally.count == 0)
        #expect(!attach.hasPendingInput)
        attach.requestNativeScroll(older: true, lines: 1)
        try await settles { !wheel.writes.isEmpty }
        #expect(wheel.tally.count == 0)
        #expect(!attach.hasPendingInput)
        wheel.now += .milliseconds(25)
        attach.requestNativeScroll(older: true, lines: 1)
        try await settles { wheel.writes.count >= 2 }
        #expect(wheel.tally.count == 0)
        #expect(!attach.hasPendingInput)
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func nativeScrollBatchesMultipleLinesIntoOneRPC() async throws {
        let wheel = Wheel()
        let session = try await wheel.open()
        let attach = try #require(wheel.attach)
        attach.requestNativeScroll(older: true, lines: 6)
        try await settles { !wheel.writes.isEmpty }
        #expect(wheel.moves == [.scroll(lines: 6, column: 40, row: 12)])
        await session.end()
    }

    @Test func kittyPlaceholderStripsPlaceholderScalarAndPreservesColumnWidth() {
        let placeholder = "\u{10EEEE}\u{0305}\u{030d}"
        let stripped = CmuxGrid.strippingKittyPlaceholders(placeholder + "ok", width: nil)
        #expect(!stripped.unicodeScalars.contains("\u{10EEEE}"))
        #expect(stripped == " ok")
        #expect(CmuxGrid.strippingKittyPlaceholders("plain text", width: nil) == "plain text")
    }

    @Test func readerRequestsGridResyncOnDecodeFailureAndClearsOnValidFrame() {
        let attachment = CmuxAttachment(surfaceID: "S1", id: "A1")
        let failLine = Data("{\"t\":\"grid\",\"gen\":1,\"surface_id\":\"S1\",\"attachment\":\"A1\",\"seq\":1,\"grid\":{}}\n".utf8)
        let okLine = Data("{\"t\":\"grid\",\"gen\":1,\"surface_id\":\"S1\",\"attachment\":\"A1\",\"seq\":2,\"grid\":{}}\n".utf8)

        var reader = CmuxHostLoop.Reader(gridDecoder: { line, _ in
            if line.contains(Data("\"seq\":2".utf8)) {
                return CmuxGrid(surfaceID: "S1", columns: 10, rows: 2)
            }
            return nil
        })

        let firstEvents = reader.read(failLine)
        #expect(firstEvents.count == 1)
        #expect(reader.takeGridResyncAttachments() == [attachment])
        #expect(reader.takeGridResyncAttachments().isEmpty)

        // Fail followed immediately by valid frame in the same chunk should clear resync.
        let bothEvents = reader.read(failLine + okLine)
        #expect(bothEvents.count == 2)
        #expect(reader.takeGridResyncAttachments().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func sliverResizeDoesNotPolluteLocalSizeOrCancelAutoResync() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: pane, sizeSettle: .milliseconds(15), write: { writes.append($0) }, release: {})
        attach.autoResyncDelay = .milliseconds(60)
        attach.autoResyncCooldown = .zero
        let session = attach.open(columns: 81, rows: 39, fitting: true)
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        writes.removeAll()

        let reports = try #require(session.sizeReports)
        var sizes = reports.makeAsyncIterator()
        _ = await sizes.next()

        // Mismatched server arms auto-resync for 81x39.
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 33, activeScreen: .alternate), sequence: 1)
        let mismatchReport = try #require(await sizes.next())
        #expect(mismatchReport.local == .init(columns: 81, rows: 39))

        session.resize(cols: 81, rows: 1)
        session.resize(cols: 8, rows: 39)
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        #expect(!writes.contains(.viewport(81, 1, take: false)))
        #expect(!writes.contains(.viewport(8, 39, take: false)))
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func heightWiggleAgainstStuckServerDoesNotRepeatAutoResync() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: pane, sizeSettle: .milliseconds(5), write: { writes.append($0) }, release: {})
        attach.autoResyncDelay = .milliseconds(20)
        attach.autoResyncCooldown = .zero
        let session = attach.open(columns: 81, rows: 17, fitting: true)
        try await settles { writes.contains(.viewport(81, 17, take: true)) }
        writes.removeAll()

        // Server is stuck at 81x33: one auto-resync fires for (81x17, 81x33).
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 33, activeScreen: .alternate), sequence: 1)
        try await settles { writes.contains(.viewport(81, 17, take: true)) }
        writes.removeAll()

        // Local height wiggles 81x16 -> 81x14 -> 81x17 while server stays stuck at 81x33:
        // zero additional auto force-resyncs may fire.
        for (step, rows) in [16, 14, 17].enumerated() {
            session.resize(cols: 81, rows: rows)
            try await settles { writes.contains(.viewport(81, rows, take: false)) }
            attach.receive(
                CmuxGrid(surfaceID: pane, columns: 81, rows: 33, activeScreen: .alternate), sequence: step + 2)
            try await Task.sleep(for: .milliseconds(60))
        }
        #expect(!writes.contains { if case .viewport(_, _, take: true) = $0 { true } else { false } })

        // Explicit manual tap clears suppression and fires immediately.
        attach.forceResyncSize(reason: "tap")
        try await settles { writes.contains(.viewport(81, 17, take: true)) }
        writes.removeAll()

        // Server converges, clearing suppression; a later mismatch may auto-resync again.
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 17, activeScreen: .alternate), sequence: 10)
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 33, activeScreen: .alternate), sequence: 11)
        try await settles { writes.contains(.viewport(81, 17, take: true)) }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func steadyStateGridWithUnchangedModesUpdatesShownAndEmitsOnlyOnModeDelta() async throws {
        let pane = UUID().uuidString
        let attach = CmuxPaneAttach(surfaceID: pane, write: { _ in }, release: {})
        let session = attach.open(columns: 40, rows: 10, fitting: false)
        var emitted: [Data] = []
        let reader = Task { @MainActor in
            for try await chunk in session.output {
                emitted.append(chunk)
            }
        }
        defer { reader.cancel() }

        let modes = [CmuxGrid.Mode(code: 1000, ansi: false, on: true)]
        let first = CmuxGrid(
            surfaceID: pane, renderEpoch: "e1", columns: 40, rows: 10, isFull: true,
            activeScreen: .alternate, modes: modes,
            rowSpans: [.init(row: 0, column: 0, text: "first")])
        attach.receive(first, sequence: 1)
        try await settles { emitted.count == 1 }
        #expect(!emitted[0].isEmpty)

        // Steady-state frame with identical modes and activeScreen must update `shown`
        // (verified via mouseTarget matching the new grid) without waking the output stream.
        let second = CmuxGrid(
            surfaceID: pane, renderEpoch: "e1", columns: 40, rows: 10, isFull: true,
            activeScreen: .alternate, modes: modes,
            rowSpans: [.init(row: 0, column: 0, text: "second")])
        attach.receive(second, sequence: 2)
        var viewport = Array(repeating: "", count: 10)
        viewport[0] = "second"
        #expect(attach.mouseTarget(column: 0, row: 0, size: .init(columns: 40, rows: 10), viewport: viewport) != nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(emitted.count == 1)

        // Now change modes: output stream wakes and emits the mode delta.
        let third = CmuxGrid(
            surfaceID: pane, renderEpoch: "e1", columns: 40, rows: 10, isFull: true,
            activeScreen: .alternate, modes: [CmuxGrid.Mode(code: 1000, ansi: false, on: false)],
            rowSpans: [.init(row: 0, column: 0, text: "third")])
        attach.receive(third, sequence: 3)
        try await settles { emitted.count == 2 }
        #expect(String(decoding: emitted[1], as: UTF8.self).contains("\u{1B}[?1000l"))
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func clampedViewportReplyDecodesAndSuppressesAutoResyncWhileAllowingManualTap() async throws {
        let line = Data(#"{"t":"result","id":7,"ok":true,"now":500,"surface_id":"S1","policy_set":true,"clamped":true,"nudges_exhausted":true,"server_size":[81,33]}"#.utf8)
        let event = try #require(CmuxEvent(line: line))
        guard case .result(7, .success(let decodedReply)) = event else {
            Issue.record("Expected ok result event")
            return
        }
        #expect(decodedReply.viewportClamped == true)
        #expect(decodedReply.viewportServerSize == CmuxReply.ViewportSize(columns: 81, rows: 33))

        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(
            surfaceID: pane,
            sizeSettle: .milliseconds(10),
            write: { writes.append($0) },
            typedWrite: { input in
                writes.append(input)
                if case .viewport = input { return decodedReply }
                return nil
            },
            release: {})
        attach.autoResyncDelay = .milliseconds(25)
        attach.autoResyncCooldown = .zero
        let session = attach.open(columns: 81, rows: 39, fitting: true)
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        writes.removeAll()

        // Host already reported clamped/nudges_exhausted at 81x33: even the first auto-resync is suppressed.
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 33, activeScreen: .alternate), sequence: 1)
        try await Task.sleep(for: .milliseconds(80))
        #expect(!writes.contains(.viewport(81, 39, take: true)))

        // Manual tap still forces a resync immediately.
        attach.forceResyncSize(reason: "tap")
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func sliverOpeningFitDefersAutomaticallyUntilFirstValidResize() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: pane, sizeSettle: .milliseconds(10), write: { writes.append($0) }, release: {})
        let session = attach.open(columns: 8, rows: 1, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        // Opening on a sliver sends no viewport RPC and keeps automatic fitting enabled.
        #expect(await ownership.opened() == .taken)
        #expect(writes.isEmpty)

        // First valid resize automatically takes the size without any manual ownership.fit() tap.
        session.resize(cols: 81, rows: 39)
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        #expect(!writes.contains(.viewport(8, 1, take: true)))
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func deferredOpeningFitQueuedBeforeViewerLeftReleasesSizeAfterDrain() async throws {
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(surfaceID: pane, sizeSettle: .milliseconds(10), write: { writes.append($0) }, release: {})
        let session = attach.open(columns: 8, rows: 1, fitting: true)
        let ownership = try #require(session.sizeOwnership)
        let reports = try #require(session.sizeReports)
        var latestReport: TerminalSizeReport?
        let watcher = Task { @MainActor in
            for await report in reports { latestReport = report }
        }
        defer { watcher.cancel() }

        // Enqueue valid resize and viewerLeft in the same turn before the pump drains.
        session.resize(cols: 81, rows: 39)
        ownership.viewerLeft()

        try await settles { writes == [.viewport(81, 39, take: true), .clearViewport] }
        try await settles { latestReport?.owner == "other" }
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func clampedViewportReplyStopsConvergenceRetries() async throws {
        let line = Data(#"{"t":"result","id":9,"ok":true,"now":500,"surface_id":"S1","policy_set":true,"clamped":true,"nudges_exhausted":true,"server_size":[81,39]}"#.utf8)
        let event = try #require(CmuxEvent(line: line))
        guard case .result(9, .success(let clampedReply)) = event else {
            Issue.record("Expected ok result event")
            return
        }
        let pane = UUID().uuidString
        var writes: [CmuxPaneAttach.Input] = []
        let attach = CmuxPaneAttach(
            surfaceID: pane,
            sizeSettle: .milliseconds(10),
            write: { writes.append($0) },
            typedWrite: { input in
                writes.append(input)
                if case .viewport = input { return clampedReply }
                return nil
            },
            release: {})
        let session = attach.open(columns: 81, rows: 39, fitting: true)
        try await settles { writes.contains(.viewport(81, 39, take: true)) }
        attach.receive(CmuxGrid(surfaceID: pane, columns: 81, rows: 39, activeScreen: .primary), sequence: 1)
        writes.removeAll()

        // Composer wraps to 14 rows while server remains clamped at 81x39: one viewport call, no retry loop.
        session.resize(cols: 81, rows: 14)
        try await settles { writes.contains(.viewport(81, 14, take: false)) }
        try await Task.sleep(for: .milliseconds(80))
        let retryCount = writes.filter { $0 == .viewport(81, 14, take: false) }.count
        #expect(retryCount == 1)

        // A repeated resize to the same already-clamped size sends no redundant settle RPCs.
        session.resize(cols: 81, rows: 14)
        try await Task.sleep(for: .milliseconds(50))
        #expect(writes.filter { $0 == .viewport(81, 14, take: false) }.count == 1)
        await session.end()
    }
}
