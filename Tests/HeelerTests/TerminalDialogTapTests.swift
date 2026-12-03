import Foundation
import Testing
@testable import Heeler

@MainActor
struct TerminalDialogTapTests {
    @Test(arguments: ["claude-heads-up-52", "claude-heads-up-100"])
    func aHeadsUpDigitBelongsOnlyToItsPaintedLabel(fixture: String) throws {
        let screen = try ScreenFixture.screen(fixture)
        let offer = try #require(ClaudeHeadsUp.read(screen))
        var viewport = screen.rows.map(\.text)
        let option = try #require(offer.options.first)
        func targets(_ width: Int) -> [ClaudeHeadsUp.Option] {
            offer.targets(screen: screen, viewport: viewport, columns: width, firstRow: 0)
        }
        #expect(targets(screen.columns).contains(option))
        #expect(option.digit == "1")
        #expect(option.columns.count == "1: Learn more".count)
        #expect(!targets(option.columns.lowerBound + 2).contains(option))
        viewport[option.row - 1] = "a different notice"
        #expect(targets(screen.columns).isEmpty)
        let copy = ScreenFixture.synthetic(screen.rows.map(\.text))
        #expect(ClaudeHeadsUp.read(copy) == nil)
    }

    @Test func headsUpKeepsTheHotkeysWhenThePluginWrapsItsButtons() throws {
        let text = try ScreenFixture.text("claude-heads-up-52-short")
        let wrap = text.replacingOccurrences(of: "   \u{1B}[34m0:",
            with: "\n  \u{1B}[34m3:\u{1B}[0m What is this   \u{1B}[34m0:")
        let offer = try #require(ClaudeHeadsUp.read(ANSIScreenDecoder.decode(wrap)))
        #expect(offer.options.map(\.digit) == ["1", "2", "3", "0"])
        #expect(offer.options[2].row == offer.options[1].row + 1)
    }

    private func question() throws -> ANSIScreen {
        try ScreenFixture.screen("claude-39-c8-phone-question-titled-rule")
    }

    @Test func onlyParserOwnedRowsBecomeTargetsOnTheDisplayedGrid() throws {
        let screen = try question()
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        let viewport = screen.rows.map(\.text)
        func target(_ row: Int, _ col: Int = 5, columns: Int = 80, scroll: Bool = false) -> TerminalDialogChoice? {
            TerminalDialogLayout(dialog: dialog, screen: screen, viewport: viewport,
                                 columns: columns, firstRow: 0, live: !scroll).choice(row: row, column: col)
        }
        #expect(target(31) == .option(1))
        #expect(target(32) == .option(1))
        #expect(target(34) == .option(2))
        #expect(target(35) == .option(3))
        #expect(target(37) == .option(4))
        #expect(target(29) == nil)
        #expect(target(36) == nil)
        #expect(target(31, 74) == nil)
        #expect(target(31, scroll: true) == nil)

        let clipped = viewport.dropFirst(30).prefix(7).map { String($0.prefix(60)) }
        let partial = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: clipped,
                                           columns: 60, firstRow: 30, live: true)
        #expect(partial.choice(row: 3, column: 5) == .option(2))
        var stale = clipped
        stale[3] = "  2. Delete everything"
        let changed = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: stale,
                                           columns: 60, firstRow: 30, live: true)
        #expect(changed.choice(row: 3, column: 5) == nil)
        let descriptionOnly = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: [viewport[34]],
                                                  columns: 60, firstRow: 34, live: true)
        #expect(descriptionOnly.targets.isEmpty)
    }

    @Test func trackedClaudeOptionsLeaveTheTapToThePaneAndKeepAnAccessibleLabelCell() throws {
        let screen = try question()
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        let viewport = screen.rows.map(\.text)
        func layout(tracksMouse: Bool) -> TerminalDialogLayout {
            TerminalDialogLayout(dialog: dialog, screen: screen, viewport: viewport, columns: 80,
                                 firstRow: 0, live: true, tracksMouse: tracksMouse)
        }
        let tracked = layout(tracksMouse: true)
        #expect(tracked.keyTargets.isEmpty)
        let large = try #require(tracked.targets.first { $0.choice == .option(2) })
        #expect(large.row == 33)
        #expect(large.activationColumn == 5)

        let untracked = layout(tracksMouse: false)
        #expect(untracked.keyTargets.contains { $0.choice == .option(2) && $0.row == 33 })
    }

    @Test func aWrappedMouseOptionClicksTheStartOfItsLabelAndNeverItsContinuation() throws {
        let ansi = try ScreenFixture.text("claude-39-c8-phone-question-titled-rule")
            .replacingOccurrences(of: "2.\u{1B}[0m Large", with: "2.\u{1B}[0m Review changes")
            .replacingOccurrences(of: "Choose the large size", with: "\u{1B}[0mbefore release")
        let screen = ANSIScreenDecoder.decode(ansi)
        #expect(screen.columns == 62)
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        #expect(dialog.option(2)?.label == "Review changes before release")
        let layout = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: screen.rows.map(\.text),
                                          columns: 80, firstRow: 0, live: true, tracksMouse: true)
        let cells = layout.accessibilityTargets.filter { $0.choice == .option(2) }
        #expect(cells.map(\.row) == [33])
        #expect(cells.first?.activationColumn == 5)
    }

    @Test func aRepeatedLabelBesideOtherContentCannotCreateAnAccessibleMouseAction() throws {
        let ansi = try ScreenFixture.text("claude-39-c8-phone-question-titled-rule")
            .replacingOccurrences(of: "2.\u{1B}[0m Large", with: "2.\u{1B}[0m Review changes\u{1B}[38;2;153;153;153m · Review changes")
        let screen = ANSIScreenDecoder.decode(ansi)
        #expect(screen.columns == 62)
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        #expect(dialog.option(2)?.label == "Review changes")
        let layout = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: screen.rows.map(\.text),
                                          columns: 80, firstRow: 0, live: true, tracksMouse: true)
        #expect(!layout.accessibilityTargets.contains { $0.choice == .option(2) })
        #expect(layout.keyTargets.isEmpty)
    }

    @Test func wideCellsAndHorizontalClippingUseTheDisplayedColumns() throws {
        let ansi = try ScreenFixture.text("claude-39-c8-phone-question-titled-rule")
        let screen = ANSIScreenDecoder.decode(ansi.replacingOccurrences(of: "Large", with: "青色"))
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        let row = screen.rows[33].text
        let layout = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: [row],
                                          columns: 50, firstRow: 33, live: true)
        #expect(layout.choice(row: 0, column: 8) == .option(2))
        #expect(layout.choice(row: 0, column: 9) == nil)
        let cut = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: ["  2. 青"],
                                       columns: 8, firstRow: 33, live: true)
        #expect(cut.targets.isEmpty)
    }

    @Test func screenAnchoredPrimaryCanBeActedOnWithLongHistory() {
        var grid = CmuxGrid(columns: 90, rows: 30, scrollbackRows: 240, historyRows: 600)
        #expect(!grid.showsLiveRows)
        grid.anchor = "viewport"
        #expect(!grid.showsLiveRows)
        grid.anchor = "screen"
        #expect(grid.showsLiveRows)
        grid.activeScreen = .alternate
        grid.anchor = nil
        #expect(grid.showsLiveRows)
        grid.isFull = false
        #expect(!grid.showsLiveRows)
    }

    @Test func aMultiSelectToggleCannotSubmitAndTabsStopAtTheirPage() throws {
        let screen = try ScreenFixture.screen("claude-08-c4-auq-q1")
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        let layout = TerminalDialogLayout(dialog: dialog, screen: screen, viewport: screen.rows.map(\.text),
                                          columns: screen.columns, firstRow: 0, live: true)
        #expect(layout.choice(row: 24, column: 15) == .tab("Size"))
        #expect(try TerminalDialogAnswer.plan(.option(2), on: dialog).steps ==
                [.keys(["2"]), .expect(.checked([2]))])
        #expect(try TerminalDialogAnswer.plan(.tab("Submit"), on: dialog).steps ==
                [.keys(["right"]), .expect(.page("Size")), .keys(["right"]), .expect(.page(ClaudeDialogParser.reviewPage))])
        let review = try #require(ClaudeDialogParser.parse(ScreenFixture.screen("claude-14-c4-review")).dialog)
        #expect(try TerminalDialogAnswer.plan(.option(1), on: review).steps == [.keys(["1"])])
    }

    @Test func aSingleSelectAnswerAndAReviewSubmitAskForConfirmation() throws {
        let dialog = try #require(BlockedDialogParser.parse(question(), program: .claude).dialog)
        let answer = try #require(TerminalClickConfirmation.reading(of: .option(2), in: dialog))
        #expect(answer.confirms)
        #expect(answer.label == dialog.option(2)?.label)
        #expect(answer.choice == .option(2))

        let review = try #require(ClaudeDialogParser.parse(ScreenFixture.screen("claude-14-c4-review")).dialog)
        let submit = try #require(TerminalClickConfirmation.reading(of: .option(1), in: review))
        #expect(submit.confirms)
    }

    @Test func aMultiSelectToggleAndTheNavigationRowsClickAtOnce() throws {
        let screen = try ScreenFixture.screen("claude-08-c4-auq-q1")
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        #expect(dialog.option(2)?.isChecked != nil)
        let toggle = try #require(TerminalClickConfirmation.reading(of: .option(2), in: dialog))
        #expect(!toggle.confirms)
        let tab = try #require(TerminalClickConfirmation.reading(of: .tab("Size"), in: dialog))
        #expect(!tab.confirms)
        let notes = try #require(TerminalClickConfirmation.reading(of: .notes, in: dialog))
        #expect(!notes.confirms)
        #expect(TerminalClickConfirmation.reading(of: .option(99), in: dialog) == nil)
    }

    @Test func theSettingDefaultsToOnAndReadsWhatIsStored() throws {
        let name = "confirm47-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(TerminalClickConfirmation.isEnabled(in: defaults))
        defaults.set(false, forKey: TerminalClickConfirmation.defaultsKey)
        #expect(!TerminalClickConfirmation.isEnabled(in: defaults))
        defaults.set(true, forKey: TerminalClickConfirmation.defaultsKey)
        #expect(TerminalClickConfirmation.isEnabled(in: defaults))
    }

    @Test func armExpiresAndConfirmationConsumesIt() {
        var arm = TerminalDialogArm()
        let now = ContinuousClock.now
        let firstTap = arm.tap(.option(1), now: now)
        #expect(!firstTap)
        let switchedOption = arm.tap(.option(2), now: now)
        #expect(!switchedOption)
        let afterExpiry = arm.tap(.option(2), now: now + .seconds(5))
        #expect(!afterExpiry)
        let confirmation = arm.tap(.option(2), now: now + .seconds(6))
        #expect(confirmation)
        let afterConfirmation = arm.tap(.option(2), now: now + .seconds(6))
        #expect(!afterConfirmation)
        arm.clear()
        let afterClear = arm.tap(.option(2), now: now + .seconds(6))
        #expect(!afterClear)
    }

    /// The phone question with `edit` applied to its raw rows, as the Host's screen.
    private func questionScreen(edit: (inout [String]) -> Void = { _ in }) throws -> ANSIScreen {
        var rows = try ScreenFixture.text("claude-39-c8-phone-question-titled-rule").components(separatedBy: "\r\n")
        edit(&rows)
        return ScreenFixture.synthetic(rows)
    }

    /// What `TerminalDialogInteraction.refresh` reads from the Host's `screen` while Ghostty shows `shown`.
    private func read(_ screen: ANSIScreen, shown: ANSIScreen? = nil, tracksMouse: Bool = true)
        throws -> (dialog: BlockedDialog, layout: TerminalDialogLayout) {
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        let text = (shown ?? screen).rows.map(\.text)
        return (dialog, TerminalDialogLayout(dialog: dialog, screen: screen, viewport: text, columns: 80,
                                             firstRow: 0, live: true, tracksMouse: tracksMouse))
    }

    private func target(row: Int = 33) -> CmuxPaneAttach.MouseTarget {
        .init(grid: CmuxGrid(columns: 80, rows: 40, scrollbackRows: 0, historyRows: 0), size: .init(columns: 80, rows: 40),
              column: 5, row: row, acceptedInput: 0, epoch: 0)
    }

    private func held(_ choice: TerminalDialogChoice, in dialog: BlockedDialog) -> TerminalClickConfirmation.Held {
        .init(target: target(), choice: choice, label: "Large", dialog: dialog.fingerprint)
    }

    @Test func aStatusLineRepaintingAboveTheDialogKeepsTheHoldWhicheverPaintComesFirst() throws {
        let before = try read(try questionScreen())
        let ticked = try questionScreen { $0[0] = "Working (2m 5s, 1 file)" }
        let confirmation = TerminalClickConfirmation()
        let reading = try #require(TerminalClickConfirmation.reading(of: .option(2), in: before.dialog))
        #expect(confirmation.tap(target(), reading: reading, enabled: true))
        #expect(before.layout.verified)

        // The Host's new screen arrives while Ghostty still shows the old text: no cell is known.
        let early = try read(ticked, shown: try questionScreen())
        #expect(early.dialog.fingerprint == before.dialog.fingerprint)
        #expect(early.layout.targets.isEmpty && !early.layout.verified)
        confirmation.keep(dialog: early.dialog, layout: early.layout)
        #expect(confirmation.held?.label == before.dialog.option(2)?.label)

        // Ghostty catches up: the cell is verified again.
        let converged = try read(ticked)
        #expect(converged.layout.verified)
        confirmation.keep(dialog: converged.dialog, layout: converged.layout)
        #expect(confirmation.held != nil)

        // And the other order: Ghostty's text first, the Host's screen behind it.
        let late = try read(try questionScreen(), shown: ticked)
        #expect(!late.layout.verified)
        confirmation.keep(dialog: late.dialog, layout: late.layout)
        #expect(confirmation.held != nil)
    }

    @Test func theHoldFollowsTheDialogWhenItMovesDownOneRow() throws {
        let before = try read(try questionScreen())
        let moved = try read(try questionScreen { $0.insert("", at: 0) })
        #expect(moved.dialog.fingerprint == before.dialog.fingerprint)
        let held = held(.option(2), in: before.dialog)
        #expect(TerminalClickConfirmation.holds(held, dialog: moved.dialog, layout: moved.layout))
        let was = try #require(before.layout.targets.first { $0.choice == .option(2) && $0.activationColumn != nil })
        let now = try #require(moved.layout.targets.first { $0.choice == .option(2) && $0.activationColumn != nil })
        #expect(now.row == was.row + 1)
        #expect(now.activationColumn == was.activationColumn)
    }

    @Test func aReplacedDialogOrAChoiceThatIsNotThereOrAProgramThatStoppedReadingTheMouseEndsTheHold() throws {
        let before = try read(try questionScreen())
        let held = held(.option(2), in: before.dialog)
        #expect(TerminalClickConfirmation.holds(held, dialog: before.dialog, layout: before.layout))

        let other = try read(try ScreenFixture.screen("claude-08-c4-auq-q1"))
        #expect(other.dialog.fingerprint != before.dialog.fingerprint)
        #expect(!TerminalClickConfirmation.holds(held, dialog: other.dialog, layout: other.layout))
        #expect(!TerminalClickConfirmation.holds(held, dialog: nil, layout: nil))

        let absent = self.held(.option(9), in: before.dialog)
        #expect(before.layout.verified)
        #expect(!TerminalClickConfirmation.holds(absent, dialog: before.dialog, layout: before.layout))

        let plain = try read(try questionScreen(), tracksMouse: false)
        #expect(!TerminalClickConfirmation.holds(held, dialog: plain.dialog, layout: plain.layout))
    }

    @Test func guardedWriterChecksTheScreenAtDelivery() async throws {
        let screen = try question()
        let dialog = try #require(BlockedDialogParser.parse(screen, program: .claude).dialog)
        let moved = try ScreenFixture.screen("claude-11-c4-q2")
        let raw = try ScreenFixture.text("claude-39-c8-phone-question-titled-rule")
        let rows = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var movedPointer = rows
        movedPointer[31] = rows[31].replacingOccurrences(of: "❯", with: " ")
        movedPointer[33] = "❯" + rows[33].dropFirst()
        let changedFocus = ANSIScreenDecoder.decode(movedPointer.joined(separator: "\n"))
        let keys = KeyLog()
        func run(with final: ANSIScreen, connected: Bool) async throws {
            var io = BlockedScreenIO.unavailable
            io.readScreen = { screen }
            io.typeWhileShowing = { input, check in
                guard await check(final), connected else { throw TransportError.cancelled }
                if case .keys(let batch) = input { await keys.append(batch) }
            }
            try await TerminalDialogAnswer.send(.option(2), on: dialog, io: io, current: { true })
        }
        await #expect(throws: (any Error).self) { try await run(with: moved, connected: true) }
        await #expect(throws: (any Error).self) { try await run(with: changedFocus, connected: true) }
        await #expect(throws: (any Error).self) { try await run(with: screen, connected: false) }
        #expect(keys.values.isEmpty)
        try await run(with: screen, connected: true)
        #expect(keys.values == ["2"])
    }

    @MainActor private final class KeyLog {
        var values: [String] = []
        func append(_ batch: [String]) { values += batch }
    }
}

/// Reproduces build 48: an Antigravity CLI command permission, option 2 held, Send pressed, and the dialog
/// stayed. agy answers a digit and does not take a click, so Send must type the digit, and a choice that
/// changed nothing on screen must say so.
@MainActor
extension TerminalDialogTapTests {
    private static let ansiblePlaybook = "'/Users/dev/.cache/venv/bin/ansible-playbook'"

    /// The rows of the phone's screen as the Host read them, styled as agy 1.5.3 draws them (the bold title and
    /// the grey rule, the selected row in blue, the key names bold), wrapped options and footer included.
    private func ansibleScreen() -> ANSIScreen {
        let esc = "\u{1B}[0m"
        func styled(_ codes: String, _ text: String) -> String { "\(esc)\u{1B}[\(codes)m\(text)\(esc)" }
        let width = 80
        let footerLeft = "esc to cancel"
        let model = "Gemini 4 Neon · high"
        let gap = String(repeating: " ", count: width - footerLeft.count - model.count)
        let rows = [
            "Thought for 1m 33s (Commit identifier verified for the target repository ...)",
            "",
            styled("1;38;5;3", "Command"),
            styled("38;5;8", String(repeating: "─", count: width)),
            styled("38;5;7", "Reason: The playbook upgrades Xcode via the Mac App Store (mas upgrade),"),
            styled("38;5;7", "accepts system-wide Xcode licenses with sudo, and deletes CoreSimulator"),
            styled("38;5;7", "runtimes (xcrun simctl runtime delete notSupported) across four Studio"),
            styled("38;5;7", "hosts, which cannot be undone."),
            "",
            styled("1;38;5;7", "Requesting permission for:"),
            styled("38;5;7", "   cd /Users/dev/infra/deploy/ansible &&"),
            styled("38;5;7", "/Users/dev/.cache/venv/bin/ansible-playbook -i inventory.yml"),
            styled("38;5;7", "site.yml --tags xcode,coresimulator,rtool"),
            "",
            styled("1", "Run this command?"),
            styled("38;5;12", "> 1. Yes, run command"),
            "  2. Yes, and always allow in this conversation for commands that start with",
            Self.ansiblePlaybook,
            "  3. Yes, and always allow for commands that start with",
            "\(Self.ansiblePlaybook) (Persist to",
            "settings.json)",
            "  4. No, cancel",
            "",
            "  " + styled("1;38;5;12", "↑/↓") + styled("38;5;8", " Navigate · ") + styled("1;38;5;12", "tab")
                + styled("38;5;8", " Amend · ") + styled("1;38;5;12", "ctrl+g")
                + styled("38;5;8", " edit/expand command"),
            styled("38;5;8", footerLeft + gap) + styled("2", model),
        ]
        return ANSIScreenDecoder.decode(rows.joined(separator: "\r\n"))
    }

    private func ansibleDialog() throws -> BlockedDialog {
        try #require(BlockedDialogParser.parse(ansibleScreen(), program: .agy).dialog)
    }

    private func ansibleLayout(_ dialog: BlockedDialog) -> TerminalDialogLayout {
        let screen = ansibleScreen()
        return TerminalDialogLayout(dialog: dialog, screen: screen, viewport: screen.rows.map(\.text), columns: 80,
                                    firstRow: 0, live: true, tracksMouse: true)
    }

    private final class Writes {
        var typed: [TerminalDialogChoice] = []
        var clicks = 0
        var typingAccepted = true
        var finish: (@MainActor (TerminalClickConfirmation.Writing) -> Void)?
    }

    private func makeConfirmation(writing writes: Writes) -> TerminalClickConfirmation {
        let confirmation = TerminalClickConfirmation()
        confirmation.deliveryDeadline = .milliseconds(40)
        confirmation.deliver = { _ in writes.clicks += 1 }
        confirmation.typeChoice = { choice, _, finished in
            guard writes.typingAccepted else { return false }
            writes.typed.append(choice)
            writes.finish = finished
            return true
        }
        let aimed = target()
        confirmation.resolve = { _, _ in aimed }
        return confirmation
    }

    private func holdOption2(on confirmation: TerminalClickConfirmation, in dialog: BlockedDialog) throws {
        let reading = try #require(TerminalClickConfirmation.reading(of: .option(2), in: dialog))
        #expect(confirmation.tap(target(), reading: reading, enabled: true))
    }

    private func moved(_ tapped: CmuxPaneAttach.MouseTarget, epoch: Int = 0, input: Int = 0) -> CmuxPaneAttach.MouseTarget {
        CmuxPaneAttach.MouseTarget(grid: tapped.grid, size: tapped.size, column: tapped.column, row: tapped.row,
                                   acceptedInput: tapped.acceptedInput + input, epoch: tapped.epoch + epoch)
    }

    @Test func theAnswerOfAnAgyPermissionIsItsDigitAndAClaudeQuestionsIsAClick() throws {
        let dialog = try ansibleDialog()
        #expect(dialog.kind == .agyCommand)
        #expect(dialog.options.count == 4)
        let agy = try #require(TerminalClickConfirmation.reading(of: .option(2), in: dialog))
        #expect(agy.confirms)
        #expect(agy.answer == .keys)

        let claude = try #require(BlockedDialogParser.parse(question(), program: .claude).dialog)
        #expect(try #require(TerminalClickConfirmation.reading(of: .option(2), in: claude)).answer == .click)
    }

    @Test func theDigitReachesAgyThroughTheRealAnswerWriterWhileThePaneReadsTheMouse() async throws {
        let dialog = try ansibleDialog()
        #expect(try TerminalDialogAnswer.plan(.option(2), on: dialog).steps == [.keys(["2"])])
        let screen = ansibleScreen()
        let keys = KeyLog()
        var io = BlockedScreenIO.unavailable
        io.readScreen = { screen }
        io.typeWhileShowing = { input, check in
            guard await check(screen) else { throw TransportError.cancelled }
            if case .keys(let batch) = input { await keys.append(batch) }
        }
        try await TerminalDialogAnswer.send(.option(2), on: dialog, io: io, current: { true })
        #expect(keys.values == ["2"])
    }

    @Test func theLayoutOfTheWrappedOptionsOffersTheMouseCellThatHoldsTheChoice() throws {
        let dialog = try ansibleDialog()
        let layout = ansibleLayout(dialog)
        #expect(layout.verified)
        let rows = layout.targets.filter { $0.choice == .option(2) }.map(\.row)
        #expect(Set(rows).isSuperset(of: [16, 17]))
        let third = layout.targets.filter { $0.choice == .option(3) }.map(\.row)
        #expect(Set(third).isSuperset(of: [18, 19, 20]))
        #expect(layout.targets.contains { $0.choice == .option(2) && $0.activationColumn != nil })
        let held = TerminalClickConfirmation.Held(target: target(), choice: .option(2), label: "x",
                                                  dialog: dialog.fingerprint, answer: .keys)
        #expect(TerminalClickConfirmation.holds(held, dialog: dialog, layout: layout))
    }

    @Test func sendOnAnAgyChoiceTypesItAndClicksNothing() throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        try holdOption2(on: confirmation, in: ansibleDialog())
        #expect(confirmation.held?.answer == .keys)
        confirmation.send()
        #expect(writes.typed == [.option(2)])
        #expect(writes.clicks == 0)
        #expect(confirmation.held == nil)
        #expect(confirmation.attempt?.writing == true)
        #expect(confirmation.attempt?.failed == false)
    }

    @Test func theDeadlineRunsFromTheWritesLandingNotFromItsStart() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        try holdOption2(on: confirmation, in: ansibleDialog())
        confirmation.send()
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt?.failed == false)
        #expect(confirmation.attempt?.writing == true)
        writes.finish?(.sent(after: nil))
        #expect(confirmation.attempt?.writing == false)
        #expect(confirmation.attempt?.failed == false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt?.failed == true)
    }

    @Test func aWriteThatNeverLeftIsNotDeliveredAtOnceAndAWriteThatNeverEndsAtTheLimit() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        writes.finish?(.notSent)
        #expect(confirmation.attempt?.failed == true)

        confirmation.writeLimit = .milliseconds(40)
        confirmation.retry()
        #expect(writes.typed == [.option(2), .option(2)])
        #expect(confirmation.attempt?.failed == false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt?.failed == true)
        writes.finish?(.sent(after: nil))
        #expect(confirmation.attempt?.failed == true)
    }

    @Test func aDialogThatIsStillThereAfterTheDeadlineIsNotDeliveredAndRetryTypesItAgain() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        writes.finish?(.sent(after: nil))
        confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog))
        #expect(confirmation.attempt?.failed == false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt?.failed == true)
        #expect(confirmation.held == nil)

        confirmation.retry()
        #expect(writes.typed == [.option(2), .option(2)])
        #expect(confirmation.attempt?.failed == false)
        writes.finish?(.sent(after: nil))
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt?.failed == true)
    }

    @Test func aScreenWhoseDialogClosedOrChangedEndsTheAttemptBeforeItsDeadline() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        writes.finish?(.sent(after: nil))
        confirmation.keep(dialog: nil, layout: nil)
        #expect(confirmation.attempt == nil)
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt == nil)

        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        let other = try #require(BlockedDialogParser.parse(question(), program: .claude).dialog)
        confirmation.keep(dialog: other, layout: nil)
        #expect(confirmation.attempt?.writing == true)
        writes.finish?(.sent(after: nil))
        #expect(confirmation.attempt == nil)
    }

    @Test func onlyAScreenNewerThanTheSendCanEndTheAttempt() throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog), sequence: 5)
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        confirmation.keep(dialog: nil, layout: nil, sequence: 5)
        writes.finish?(.sent(after: 5))
        #expect(confirmation.attempt != nil)
        confirmation.keep(dialog: nil, layout: nil, sequence: 5)
        #expect(confirmation.attempt != nil)
        confirmation.keep(dialog: nil, layout: nil, sequence: 6)
        #expect(confirmation.attempt == nil)
    }

    @Test func retryWithNoOneToTypeItLeavesTheAttemptNotDelivered() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        try holdOption2(on: confirmation, in: ansibleDialog())
        confirmation.send()
        writes.finish?(.notSent)
        writes.typingAccepted = false
        confirmation.retry()
        #expect(writes.typed == [.option(2)])
        #expect(confirmation.attempt?.failed == true)
    }

    @Test func cancelAndANewTapEndTheAttemptAndItsDeadline() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        writes.finish?(.sent(after: nil))
        confirmation.cancel()
        #expect(confirmation.attempt == nil)
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt == nil)

        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        let reading = try #require(TerminalClickConfirmation.reading(of: .option(1), in: dialog))
        #expect(confirmation.tap(target(), reading: reading, enabled: true))
        #expect(confirmation.attempt == nil)
        #expect(confirmation.held?.choice == .option(1))
    }

    @Test func aSecondTapOnTheHeldAgyChoiceSendsItLikeSend() throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        try holdOption2(on: confirmation, in: dialog)
        try holdOption2(on: confirmation, in: dialog)
        #expect(writes.typed == [.option(2)])
        #expect(writes.clicks == 0)
        #expect(confirmation.attempt?.failed == false)
    }

    @Test func aSecondTapAfterOtherInputIsANewHoldNotASend() throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        try holdOption2(on: confirmation, in: dialog)
        let reading = try #require(TerminalClickConfirmation.reading(of: .option(2), in: dialog))
        #expect(confirmation.tap(moved(target(), input: 1), reading: reading, enabled: true))
        #expect(writes.typed.isEmpty)
        #expect(confirmation.held?.target.acceptedInput == 1)
    }

    @Test func theSameDialogAfterOtherInputOrANewEpochIsNeverAnsweredFromTheOldHold() throws {
        let dialog = try ansibleDialog()
        let tapped = target()
        for later in [moved(tapped, input: 1), moved(tapped, epoch: 1)] {
            let writes = Writes()
            let confirmation = makeConfirmation(writing: writes)
            try holdOption2(on: confirmation, in: dialog)
            confirmation.resolve = { _, _ in later }
            confirmation.send()
            #expect(writes.typed.isEmpty)
            #expect(confirmation.held == nil)
            #expect(confirmation.attempt == nil)
        }
    }

    @Test func aRetryAfterOtherInputOrANewEpochTypesNothingAndEndsTheAttempt() async throws {
        let dialog = try ansibleDialog()
        let tapped = target()
        for later in [moved(tapped, input: 1), moved(tapped, epoch: 1)] {
            let writes = Writes()
            let confirmation = makeConfirmation(writing: writes)
            try holdOption2(on: confirmation, in: dialog)
            confirmation.send()
            writes.finish?(.sent(after: nil))
            try await Task.sleep(for: .milliseconds(150))
            #expect(confirmation.attempt?.failed == true)
            confirmation.resolve = { _, _ in later }
            confirmation.retry()
            #expect(writes.typed == [.option(2)])
            #expect(confirmation.attempt == nil)
        }
    }

    @Test func withNoLiveMouseTargetAnAgySendAndItsRetryTypeNothing() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        try holdOption2(on: confirmation, in: dialog)
        confirmation.resolve = { _, _ in nil }
        confirmation.send()
        #expect(writes.typed.isEmpty)
        #expect(confirmation.held?.choice == .option(2))
        #expect(confirmation.attempt == nil)

        let aimed = target()
        confirmation.resolve = { _, _ in aimed }
        confirmation.send()
        writes.finish?(.sent(after: nil))
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt?.failed == true)
        confirmation.resolve = { _, _ in nil }
        confirmation.retry()
        #expect(writes.typed == [.option(2)])
        #expect(confirmation.attempt?.failed == true)
    }

    @Test func aWriteThatRunsPastItsLimitIsStoppedAndUnconfirmedNotRefused() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        var stopped = 0
        confirmation.stopTyping = { stopped += 1 }
        confirmation.writeLimit = .milliseconds(40)
        try holdOption2(on: confirmation, in: ansibleDialog())
        confirmation.send()
        try await Task.sleep(for: .milliseconds(150))
        #expect(stopped == 1)
        #expect(confirmation.attempt?.failure == .unconfirmed)
        writes.finish?(.sent(after: nil))
        #expect(confirmation.attempt?.failure == .unconfirmed)
    }

    @Test func aDefiniteRefusalAndAnUnknownWriteAreTwoFailures() throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        writes.finish?(.notSent)
        #expect(confirmation.attempt?.failure == .notDelivered)

        confirmation.retry()
        writes.finish?(.unknown)
        #expect(confirmation.attempt?.failure == .unconfirmed)
    }

    @Test func aDeadlineWithAConclusiveNewerScreenStillShowingTheDialogIsNotDelivered() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        var stopped = 0
        confirmation.stopTyping = { stopped += 1 }
        let dialog = try ansibleDialog()
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        writes.finish?(.sent(after: 7))
        confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog), sequence: 8)
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt?.failure == .notDelivered)
        #expect(stopped == 0)
    }

    @Test func aDeadlineWithNoConclusiveNewerScreenIsUnconfirmedWhateverWasSeenBefore() async throws {
        let dialog = try ansibleDialog()
        for observation in ["none", "same screen as the acknowledgment", "inconclusive newer screen"] {
            let writes = Writes()
            let confirmation = makeConfirmation(writing: writes)
            try holdOption2(on: confirmation, in: dialog)
            confirmation.send()
            confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog), sequence: 6)
            writes.finish?(.sent(after: 7))
            switch observation {
            case "same screen as the acknowledgment":
                confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog), sequence: 7)
            case "inconclusive newer screen":
                confirmation.keep(dialog: nil, layout: nil, sequence: 8, conclusive: false)
            default: break
            }
            try await Task.sleep(for: .milliseconds(150))
            #expect(confirmation.attempt?.failure == .unconfirmed, "\(observation)")
        }
    }

    @Test func aSamePromptFrameThatArrivedBeforeTheAcknowledgmentCountsOnlyWhenNewerThanIt() async throws {
        let dialog = try ansibleDialog()
        for (standingAt, acknowledgedAt, failure) in [
            (8, 7, TerminalClickConfirmation.Failure.notDelivered), (7, 7, .unconfirmed), (6, 7, .unconfirmed),
        ] {
            let writes = Writes()
            let confirmation = makeConfirmation(writing: writes)
            confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog), sequence: 5)
            try holdOption2(on: confirmation, in: dialog)
            confirmation.send()
            confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog), sequence: standingAt)
            writes.finish?(.sent(after: acknowledgedAt))
            try await Task.sleep(for: .milliseconds(150))
            #expect(confirmation.attempt?.failure == failure, "standing at \(standingAt), acknowledged at \(acknowledgedAt)")
        }
    }

    @Test func anUnrecognizedScreenSettlesNothingBeforeOrAfterTheAcknowledgment() throws {
        let dialog = try ansibleDialog()
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog), sequence: 5)
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        confirmation.keep(dialog: nil, layout: nil, sequence: 9, conclusive: false)
        writes.finish?(.sent(after: 7))
        #expect(confirmation.attempt != nil)
        confirmation.keep(dialog: nil, layout: nil, sequence: 10, conclusive: false)
        #expect(confirmation.attempt != nil)
        confirmation.keep(dialog: nil, layout: nil, sequence: 11)
        #expect(confirmation.attempt == nil)
    }

    @Test func aFencedAnswerOnAConnectionWithNoAcknowledgedLaneTypesNothing() async throws {
        let dialog = try ansibleDialog()
        let screen = ansibleScreen()
        let keys = KeyLog()
        var io = BlockedScreenIO.unavailable
        io.readScreen = { screen }
        io.typeWhileShowing = { input, check in
            guard await check(screen) else { throw TransportError.cancelled }
            if case .keys(let batch) = input { await keys.append(batch) }
        }
        await #expect(throws: (any Error).self) {
            _ = try await TerminalDialogAnswer.send(.option(2), on: dialog, io: io, fenced: true, current: { true })
        }
        #expect(keys.values.isEmpty)
    }

    @Test func aCloseBeforeTheAcknowledgmentSettlesOnlyWhenItIsNewerThanTheAcknowledgedPosition() throws {
        let dialog = try ansibleDialog()
        for (closedAt, acknowledgedAt, settled) in [(8, 7, true), (7, 7, false), (6, 7, false)] {
            let writes = Writes()
            let confirmation = makeConfirmation(writing: writes)
            confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog), sequence: 5)
            try holdOption2(on: confirmation, in: dialog)
            confirmation.send()
            confirmation.keep(dialog: nil, layout: nil, sequence: closedAt)
            #expect(confirmation.attempt?.writing == true)
            writes.finish?(.sent(after: acknowledgedAt))
            #expect((confirmation.attempt == nil) == settled, "closed at \(closedAt), acknowledged at \(acknowledgedAt)")
        }
    }

    @Test func afterTheAcknowledgmentOnlyAScreenNewerThanItSettlesTheAttempt() throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try ansibleDialog()
        confirmation.keep(dialog: dialog, layout: ansibleLayout(dialog), sequence: 5)
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        writes.finish?(.sent(after: 7))
        confirmation.keep(dialog: nil, layout: nil, sequence: 7)
        #expect(confirmation.attempt != nil)
        confirmation.keep(dialog: nil, layout: nil, sequence: 8)
        #expect(confirmation.attempt == nil)
    }

    @Test func cancelAndANewTapDuringAParkedWriteStopTheWriter() throws {
        let dialog = try ansibleDialog()
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        var stopped = 0
        confirmation.stopTyping = { stopped += 1 }
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        confirmation.cancel()
        #expect(stopped == 1)
        #expect(confirmation.attempt == nil)

        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        let other = try #require(TerminalClickConfirmation.reading(of: .option(1), in: dialog))
        #expect(confirmation.tap(target(), reading: other, enabled: true))
        #expect(stopped == 2)

        confirmation.cancel()
        try holdOption2(on: confirmation, in: dialog)
        confirmation.send()
        writes.finish?(.sent(after: nil))
        confirmation.cancel()
        #expect(stopped == 2)
    }

    @Test func aParkedWriterStopsWhenTheInputStampMovesWhileItReadsTheScreen() async throws {
        let dialog = try ansibleDialog()
        let screen = ansibleScreen()
        let gate = Gate()
        let stamp = Stamp()
        let keys = KeyLog()
        var io = BlockedScreenIO.unavailable
        io.readScreen = { await gate.wait(); return screen }
        io.typeWhileShowing = { input, check in
            guard await check(screen) else { throw TransportError.cancelled }
            if case .keys(let batch) = input { await keys.append(batch) }
        }
        let parked = io
        let sending = Task { @MainActor in
            try await TerminalDialogAnswer.send(.option(2), on: dialog, io: parked, current: { stamp.value == 0 })
        }
        try await Task.sleep(for: .milliseconds(30))
        stamp.value = 1
        await gate.open()
        await #expect(throws: (any Error).self) { try await sending.value }
        #expect(keys.values.isEmpty)
    }

    @MainActor private final class Stamp {
        var value = 0
    }

    private actor Gate {
        private var opened = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func open() {
            opened = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    @Test func withConfirmationOffAnAgyTapTypesAtOnceAndNeverClicks() throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let reading = try #require(TerminalClickConfirmation.reading(of: .option(2), in: ansibleDialog()))
        #expect(!confirmation.tap(target(), reading: reading, enabled: false))
        #expect(writes.typed == [.option(2)])
        #expect(writes.clicks == 0)
    }

    @Test func anAgyMultiSelectToggleTypesItsDigitAtOnceAndNeverClicks() throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let dialog = try #require(BlockedDialogParser.parse(
            ScreenFixture.screen("agy-100-ask-question-multiselect-62x41"), program: .agy).dialog)
        let toggle = try #require(TerminalClickConfirmation.reading(of: .option(2), in: dialog))
        #expect(!toggle.confirms)
        #expect(toggle.answer == .keys)
        #expect(!confirmation.tap(target(), reading: toggle, enabled: true))
        #expect(writes.typed == [.option(2)])
        #expect(writes.clicks == 0)
    }

    @Test func aClaudeClickIsAlsoWatchedUntilTheScreenChangesAndMayBeRetried() async throws {
        let writes = Writes()
        let confirmation = makeConfirmation(writing: writes)
        let claude = try #require(BlockedDialogParser.parse(question(), program: .claude).dialog)
        let reading = try #require(TerminalClickConfirmation.reading(of: .option(2), in: claude))
        #expect(confirmation.tap(target(), reading: reading, enabled: true))
        confirmation.send()
        #expect(writes.clicks == 1)
        #expect(writes.typed.isEmpty)
        #expect(confirmation.attempt?.failed == false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(confirmation.attempt?.failed == true)
        confirmation.retry()
        #expect(writes.clicks == 2)
        #expect(confirmation.attempt?.failed == false)
    }

    @Test func dialogLayoutTrackerSurvivesTransientUnverifiedFrameDuringLiveTick() throws {
        let before = try read(try questionScreen())
        let ticked = try questionScreen { $0[0] = "Working (2m 5s, 1 file)" }
        let early = try read(ticked, shown: try questionScreen())
        #expect(!early.layout.verified)
        #expect(early.layout.targets.isEmpty)

        let attachment = CmuxAttachment(surfaceID: "s1", id: "0123456789abcdef0123456789abcdef")
        var tracker = TerminalDialogLayoutTracker()
        _ = tracker.applyRefresh(
            dialog: before.dialog,
            screen: try questionScreen(),
            program: .claude,
            newLayout: before.layout,
            attachment: attachment,
            tracksMouse: true)
        _ = tracker.arm.tap(.option(2), now: .now)
        #expect(tracker.activationTarget(for: .option(2), in: before.dialog.fingerprint)?.activationColumn == 5)
        #expect(tracker.canAnswer(.option(2), in: before.dialog.fingerprint) != nil)

        // A transient mismatch during a live tick must not clear armed choice or drop Send target.
        let update = tracker.applyRefresh(
            dialog: early.dialog,
            screen: ticked,
            program: .claude,
            newLayout: early.layout,
            attachment: attachment,
            tracksMouse: true)
        #expect(!update.armedNotice)
        #expect(tracker.arm.choice == .option(2))
        #expect(tracker.activationTarget(for: .option(2), in: before.dialog.fingerprint)?.activationColumn == 5)
        #expect(tracker.canAnswer(.option(2), in: before.dialog.fingerprint) != nil)
    }

    @Test func localLiveTreatsNilScrollbarAsLiveWhenGridShowsLiveRows() {
        var liveGrid = CmuxGrid(columns: 80, rows: 24, scrollbackRows: 0, historyRows: 0)
        liveGrid.anchor = "screen"
        #expect(liveGrid.showsLiveRows)
        #expect(
            TerminalDialogLayoutTracker.isLocalLive(
                grid: liveGrid, usesAlternateScreen: false, scrollbar: nil, mapperRows: 24))
        #expect(
            TerminalDialogLayoutTracker.isLocalLive(
                grid: liveGrid, usesAlternateScreen: false, scrollbar: (total: 80, offset: 56, len: 24), mapperRows: 24))
        #expect(
            !TerminalDialogLayoutTracker.isLocalLive(
                grid: liveGrid, usesAlternateScreen: false, scrollbar: (total: 80, offset: 20, len: 24), mapperRows: 24))
    }

    @Test func writeInDetectorCoversFocusedAndUnfocusedClaudeAndAgyFixtures() throws {
        let focusedScreen = try ScreenFixture.screen("claude-12-c4-q2-digit3")
        let focusedDialog = try #require(BlockedDialogParser.parse(focusedScreen, program: .claude).dialog)
        let focusedState = TerminalWriteInDetector.detect(
            screen: focusedScreen, dialog: focusedDialog, program: .claude)
        let active = try #require(focusedState.activeTarget)
        #expect(active.optionNumber == 3)
        #expect(active.label == "Type something.")
        #expect(active.isFocusedOnScreen)

        let unfocusedScreen = try ScreenFixture.screen("claude-11-c4-q2")
        let unfocusedDialog = try #require(BlockedDialogParser.parse(unfocusedScreen, program: .claude).dialog)
        let unfocusedState = TerminalWriteInDetector.detect(
            screen: unfocusedScreen, dialog: unfocusedDialog, program: .claude)
        #expect(unfocusedState.activeTarget == nil)
        let option3 = try #require(unfocusedState.target(for: .option(3)))
        #expect(option3.label == "Type something.")
        #expect(!option3.isFocusedOnScreen)
        #expect(option3.focusKeys == ["3"])

        let agyScreen = try ScreenFixture.screen("agy-100-ask-question-multiselect-62x41")
        let agyDialog = try #require(BlockedDialogParser.parse(agyScreen, program: .agy).dialog)
        let agyState = TerminalWriteInDetector.detect(screen: agyScreen, dialog: agyDialog, program: .agy)
        let writeIn = try #require(agyState.availableTargets.first)
        #expect(writeIn.label == "Write-in...")
    }
}
