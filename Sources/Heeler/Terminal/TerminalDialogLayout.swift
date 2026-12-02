import Foundation
import Observation

extension ClaudeHeadsUp {
    func targets(screen: ANSIScreen, viewport: [String], columns: Int, firstRow: Int) -> [Option] {
        guard TerminalDialogLayout.matches(screen: screen, viewport: viewport, columns: columns, firstRow: firstRow)
        else { return [] }
        return options.compactMap { option in
            let local = option.row - firstRow
            guard viewport.indices.contains(local), option.columns.upperBound <= columns else { return nil }
            return Option(digit: option.digit, label: option.label, row: local, columns: option.columns)
        }
    }
}

enum TerminalDialogChoice: Hashable, Sendable {
    case option(Int)
    case tab(String)
    case notes
}

struct TerminalDialogSpan: Hashable, Sendable {
    let choice: TerminalDialogChoice
    let row: Int
    var columns: Range<Int>? = nil

    static func options(_ rows: [[Int]]) -> [Self] {
        rows.enumerated().flatMap { index, lines in
            lines.map { Self(choice: .option(index + 1), row: $0) }
        }
    }

    /// Refuse an ambiguous label or a run whose reported width we cannot reproduce.
    static func label(_ label: String, on row: ScreenRow, choice: TerminalDialogChoice) -> Self? {
        guard !label.isEmpty, row.runs.allSatisfy({ TerminalCellWidth.width(of: $0.text) == $0.width }),
              let range = row.text.range(of: label),
              row.text[range.upperBound...].range(of: label) == nil else { return nil }
        let start = TerminalCellWidth.width(of: row.text[..<range.lowerBound])
        return Self(choice: choice, row: row.index, columns: start..<(start + TerminalCellWidth.width(of: label)))
    }

    func mouseLabelColumn(on row: ScreenRow, in dialog: BlockedDialog, visible: Range<Int>) -> Int? {
        func match(_ label: String) -> Int? {
            guard let range = Self.label(label, on: row, choice: choice)?.columns,
                  visible.lowerBound <= range.lowerBound, range.upperBound <= visible.upperBound else { return nil }
            return range.lowerBound
        }
        switch choice {
        case .tab(let title): return match(title)
        case .notes: return match("Notes:")
        case .option(let ordinal):
            guard let option = dialog.option(ordinal) else { return nil }
            let complete = match(option.label)
            let pointer = dialog.program == .codex ? DialogRowScanner.codexPointer : DialogRowScanner.claudePointer
            if let numbered = DialogRowScanner.numberedOption(in: row, pointer: pointer) {
                guard numbered.number == option.number else { return nil }
                var start = numbered.labelColumn
                let afterNumber = DialogRowScanner.runs(of: row, from: start).map(\.text).joined()
                if option.isChecked != nil, afterNumber.first == "[", afterNumber.dropFirst(2).hasPrefix("] ") { start += 4 }
                if complete == start { return start }

                // A wrapped label can share only its first word with this row. That word
                // must occur once, immediately after this option's number or checkbox.
                guard let word = option.label.split(whereSeparator: \.isWhitespace).first,
                      match(String(word)) == start,
                      DialogRowScanner.runs(of: row, from: start).map(\.text).joined()
                        .split(whereSeparator: \.isWhitespace).first == word else { return nil }
                return start
            }
            guard let complete else { return nil }
            if columns != nil || complete == row.indent || row.trimmedText == "\(pointer) \(option.label)" {
                return complete
            }
            return nil
        }
    }
}

struct TerminalDialogLayout: Equatable {
    struct Target: Equatable {
        var choice: TerminalDialogChoice
        var row: Int
        var columns: Range<Int>
        var activationColumn: Int?
    }
    let tracksMouse: Bool
    /// Whether the displayed text agrees with the Host's screen on every row. Without it `targets` is
    /// empty because the two have not met yet, not because the dialog has no choices.
    private(set) var verified = false
    private(set) var targets: [Target] = []
    var keyTargets: [Target] { tracksMouse ? [] : targets }
    var accessibilityTargets: [Target] { tracksMouse ? targets.filter { $0.activationColumn != nil } : targets }

    init(dialog: BlockedDialog, screen: ANSIScreen, viewport: [String],
         columns: Int, firstRow: Int, live: Bool, tracksMouse: Bool = false) {
        self.tracksMouse = tracksMouse
        guard live, columns > 0, firstRow >= 0, !dialog.terminalChoices.isEmpty else { return }
        // The host-loop grid and Ghostty paint arrive independently. A matching option alone
        // cannot distinguish two questions with the same Yes/No rows.
        guard Self.matches(screen: screen, viewport: viewport, columns: columns, firstRow: firstRow) else { return }
        verified = true
        var hiddenChoices: Set<TerminalDialogChoice> = []
        var encountered: Set<TerminalDialogChoice> = []
        for span in dialog.terminalChoices where screen.rows.indices.contains(span.row) {
            let local = span.row - firstRow
            let width = screen.rows[span.row].contentWidth
            let cells = span.columns ?? 0..<width
            let visible = viewport.indices.contains(local) && cells.lowerBound >= 0 && !cells.isEmpty
                && cells.upperBound <= min(columns, width)
            // A description on its own cannot identify a choice whose label the phone clipped.
            let isLabelRow = encountered.insert(span.choice).inserted
            if isLabelRow, !visible { hiddenChoices.insert(span.choice) }
            guard visible, !hiddenChoices.contains(span.choice),
                  (try? TerminalDialogAnswer.plan(span.choice, on: dialog)) != nil else { continue }
            let activationColumn = tracksMouse && isLabelRow
                ? span.mouseLabelColumn(on: screen.rows[span.row], in: dialog, visible: cells) : nil
            targets.append(Target(choice: span.choice, row: local, columns: cells, activationColumn: activationColumn))
        }
    }

    func choice(row: Int, column: Int) -> TerminalDialogChoice? {
        targets.first { $0.row == row && $0.columns.contains(column) }?.choice
    }

    static func matches(screen: ANSIScreen, viewport: [String], columns: Int, firstRow: Int) -> Bool {
        guard columns > 0, firstRow >= 0 else { return false }
        for (local, visible) in viewport.enumerated() {
            let source = firstRow + local
            let expected: String
            if screen.rows.indices.contains(source) {
                guard let text = Self.visible(screen.rows[source], columns: columns) else { return false }
                expected = text
            } else { expected = "" }
            guard Self.unpad(visible) == expected else { return false }
        }
        return true
    }

    private static func unpad(_ line: String) -> String {
        String(line.dropLast(line.reversed().prefix(while: { $0 == " " }).count))
    }

    private static func visible(_ row: ScreenRow, columns: Int) -> String? {
        var text = ""
        for run in row.runs where run.column < columns {
            guard TerminalCellWidth.width(of: run.text) == run.width else { return nil }
            var x = run.column
            for character in run.text {
                x += TerminalCellWidth.width(of: character)
                guard x <= columns else { break }
                text.append(character)
            }
        }
        return unpad(text)
    }
}

struct TerminalDialogArm {
    private(set) var choice: TerminalDialogChoice?
    private var expiry: ContinuousClock.Instant?
    static let lifetime: Duration = .seconds(4)

    mutating func tap(_ next: TerminalDialogChoice, now: ContinuousClock.Instant) -> Bool {
        if choice == next, let expiry, now < expiry {
            clear()
            return true
        }
        choice = next
        expiry = now + Self.lifetime
        return false
    }

    mutating func clear() {
        choice = nil
        expiry = nil
    }
}

/// A tap that would click a choice in a program that reads the mouse, held until
/// the user sends it: with Send, with a second tap on the same choice, or not at
/// all. A toggle, a tab and a tap outside every choice answer nothing, so they
/// are never held.
///
/// The hold follows the dialog, not the screen: it stays while the dialog is the
/// one that was tapped and still offers the choice, however the rest of the
/// screen repaints or the dialog moves. Send aims the click at where the choice
/// is then.
@MainActor
@Observable
final class TerminalClickConfirmation {
    static let defaultsKey = "confirm-terminal-taps"

    struct Reading {
        let choice: TerminalDialogChoice
        let label: String
        let confirms: Bool
        var dialog: DialogFingerprint? = nil
    }

    struct Held {
        let target: CmuxPaneAttach.MouseTarget
        let choice: TerminalDialogChoice
        let label: String
        let dialog: DialogFingerprint?
    }

    private(set) var held: Held?
    @ObservationIgnored var deliver: (CmuxPaneAttach.MouseTarget) -> Void = { _ in }
    @ObservationIgnored var onChange: () -> Void = {}
    /// Where a choice of this dialog is on the screen now, or nil when the dialog or the choice is not there.
    @ObservationIgnored var resolve: (TerminalDialogChoice, DialogFingerprint?) -> CmuxPaneAttach.MouseTarget? = { _, _ in nil }

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    static func reading(of choice: TerminalDialogChoice, in dialog: BlockedDialog) -> Reading? {
        switch choice {
        case .tab(let title):
            return Reading(choice: choice, label: title, confirms: false, dialog: dialog.fingerprint)
        case .notes:
            return Reading(choice: choice, label: String(localized: "Notes"), confirms: false, dialog: dialog.fingerprint)
        case .option(let ordinal):
            guard let option = dialog.option(ordinal) else { return nil }
            let answersNothing = option.isChecked != nil || option.role == .otherText
            return Reading(choice: choice, label: option.label, confirms: !answersNothing, dialog: dialog.fingerprint)
        }
    }

    /// True when the tap was spent on the confirmation (held, sent, or it
    /// cleared a held choice); false when it clicked at once or nothing was held.
    @discardableResult
    func tap(_ target: CmuxPaneAttach.MouseTarget, reading: Reading?, enabled: Bool) -> Bool {
        let wasHeld = held != nil
        guard enabled, let reading else {
            release()
            if !enabled || !wasHeld { deliver(target) }
            return enabled && wasHeld
        }
        guard reading.confirms else { release(); deliver(target); return false }
        if let current = held, current.choice == reading.choice, current.dialog == reading.dialog {
            release()
            deliver(target)
        } else {
            hold(Held(target: target, choice: reading.choice, label: reading.label, dialog: reading.dialog))
        }
        return true
    }

    /// Clicks the held choice where it is now. With no cell to aim at yet (the screen and the Host's
    /// have not met) nothing is sent and the hold stays; input accepted since the tap, or a dialog
    /// that is gone, ends it.
    func send() {
        guard let current = held, let fresh = resolve(current.choice, current.dialog) else { return }
        release()
        guard fresh.epoch == current.target.epoch, fresh.acceptedInput == current.target.acceptedInput else { return }
        deliver(fresh)
    }

    /// Releases the hold unless `Self.holds` says it survives this read of the screen.
    func keep(dialog: BlockedDialog?, layout: TerminalDialogLayout?) {
        guard let current = held else { return }
        if !Self.holds(current, dialog: dialog, layout: layout) { release() }
    }

    /// Whether a hold survives a read of the screen. It does while the dialog is the one that was
    /// tapped and the program still reads the mouse; every other row, and the dialog's place on
    /// the screen, do not matter. A layout built from text the Host's screen has not met yet knows
    /// no cells, so it neither keeps nor drops the hold; one that has met it must still offer the
    /// choice.
    static func holds(_ held: Held, dialog: BlockedDialog?, layout: TerminalDialogLayout?) -> Bool {
        guard dialog?.fingerprint == held.dialog, let layout, layout.tracksMouse else { return false }
        guard layout.verified else { return true }
        return layout.targets.contains { $0.choice == held.choice && $0.activationColumn != nil }
    }

    /// The dialog moved with the hold kept: whatever marks the held choice is drawn again.
    func moved() {
        if held != nil { onChange() }
    }

    func cancel() { release() }

    private func release() {
        guard held != nil else { return }
        hold(nil)
    }

    private func hold(_ next: Held?) {
        held = next
        onChange()
    }
}
