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

/// A tap that would answer a choice, held until the user sends it: with Send, with a second tap on
/// the same choice, or not at all. A toggle, a tab and a tap outside every choice answer nothing, so
/// they are never held.
///
/// How the choice is answered follows the program: Claude Code takes a click on the option's label,
/// Antigravity CLI's menu takes its digit and no click. The hold follows the dialog, not the screen:
/// it stays while the dialog is the one that was tapped and still offers the choice, however the rest
/// of the screen repaints or the dialog moves. Send aims at where the choice is then, and only while
/// the pane's input is where the tap left it: a dialog that looks the same after other input is not
/// the one that was tapped.
///
/// After Send the answer is watched, not assumed. It is sending while the write is under way, which no
/// screen ends, and then until a screen newer than the Host's acknowledgment of the write shows the
/// dialog closed or changed; a close that reached the phone before the acknowledgment did counts when
/// it is newer than the acknowledged position. It is not delivered when the write did not leave, or
/// when a conclusive newer screen still shows the same dialog at the deadline, which runs from the
/// acknowledgment; it is unconfirmed when the write may have left, ran past its limit and was stopped,
/// or the deadline came with no conclusive newer screen.
@MainActor
@Observable
final class TerminalClickConfirmation {
    static let defaultsKey = "confirm-terminal-taps"

    enum Answer: Equatable, Sendable {
        case click
        case keys

        static func of(_ program: ChatProgram) -> Self { program == .agy ? .keys : .click }
    }

    /// How a typed answer ended: the Host took it (with the position of its screen then, when it says),
    /// it never left, or it may have left.
    enum Writing: Equatable, Sendable {
        case sent(after: Int?)
        case notSent
        case unknown
    }

    struct Reading {
        let choice: TerminalDialogChoice
        let label: String
        let confirms: Bool
        var dialog: DialogFingerprint? = nil
        var answer: Answer = .click
    }

    struct Held {
        let target: CmuxPaneAttach.MouseTarget
        let choice: TerminalDialogChoice
        let label: String
        let dialog: DialogFingerprint?
        var answer: Answer = .click
    }

    /// Why an attempt is over without the dialog having closed: the answer never left, or it may have.
    enum Failure: Sendable {
        case notDelivered
        case unconfirmed
    }

    /// A choice that was sent and not yet seen to land.
    struct Attempt {
        fileprivate let id: UUID
        let held: Held
        fileprivate let clicks: Int
        fileprivate(set) var since: Int?
        fileprivate(set) var closedAt: Int?
        fileprivate(set) var standingAt: Int?
        fileprivate(set) var sawItStanding = false
        fileprivate(set) var writing: Bool
        fileprivate(set) var failure: Failure?

        var failed: Bool { failure != nil }
    }

    static let defaultDeadline: Duration = .seconds(2)
    static let defaultWriteLimit: Duration = .seconds(10)

    private(set) var held: Held?
    private(set) var attempt: Attempt?
    @ObservationIgnored var deliveryDeadline: Duration = TerminalClickConfirmation.defaultDeadline
    @ObservationIgnored var writeLimit: Duration = TerminalClickConfirmation.defaultWriteLimit
    @ObservationIgnored var deliver: (CmuxPaneAttach.MouseTarget) -> Void = { _ in }
    @ObservationIgnored var onChange: () -> Void = {}
    /// Stops a typed answer that is still under way.
    @ObservationIgnored var stopTyping: () -> Void = {}
    /// Where a choice of this dialog is on the screen now, or nil when the dialog or the choice is not there.
    @ObservationIgnored var resolve: (TerminalDialogChoice, DialogFingerprint?) -> CmuxPaneAttach.MouseTarget? = { _, _ in nil }
    /// Types a choice of this dialog as the program takes it, true once the typing is under way and false
    /// when the dialog on screen is not that one. `finished` says how the typing ended.
    @ObservationIgnored var typeChoice: (TerminalDialogChoice, DialogFingerprint?, @escaping @MainActor (Writing) -> Void)
        -> Bool = { _, _, _ in false }
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var seen: Int?

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    static func reading(of choice: TerminalDialogChoice, in dialog: BlockedDialog) -> Reading? {
        let answer = Answer.of(dialog.program)
        switch choice {
        case .tab(let title):
            return Reading(choice: choice, label: title, confirms: false, dialog: dialog.fingerprint, answer: answer)
        case .notes:
            return Reading(choice: choice, label: String(localized: "Notes"), confirms: false,
                           dialog: dialog.fingerprint, answer: answer)
        case .option(let ordinal):
            guard let option = dialog.option(ordinal) else { return nil }
            let answersNothing = option.isChecked != nil || option.role == .otherText
            return Reading(choice: choice, label: option.label, confirms: !answersNothing,
                           dialog: dialog.fingerprint, answer: answer)
        }
    }

    /// True when the tap was spent on the confirmation (held, sent, or it
    /// cleared a held choice); false when it answered at once or nothing was held.
    @discardableResult
    func tap(_ target: CmuxPaneAttach.MouseTarget, reading: Reading?, enabled: Bool) -> Bool {
        let wasHeld = held != nil
        guard enabled, let reading else {
            release()
            if !enabled || !wasHeld { answerAtOnce(target, reading) }
            return enabled && wasHeld
        }
        guard reading.confirms else { release(); answerAtOnce(target, reading); return false }
        if let current = held, current.choice == reading.choice, current.dialog == reading.dialog,
           current.target.epoch == target.epoch, current.target.acceptedInput == target.acceptedInput {
            if current.answer == .keys {
                send()
            } else {
                release()
                deliver(target)
                start(current, id: UUID(), clicks: 1, writing: false)
            }
        } else {
            hold(Held(target: target, choice: reading.choice, label: reading.label, dialog: reading.dialog,
                      answer: reading.answer))
        }
        return true
    }

    /// Answers the held choice where it is now. With nothing to answer yet (the screen and the Host's
    /// have not met, or the dialog is not the one on screen) nothing is sent and the hold stays; input
    /// accepted since the tap, or a dialog that is gone, ends it.
    func send() {
        guard let current = held else { return }
        let id = UUID()
        switch dispatch(current, id: id, alreadyClicked: 0) {
        case .unavailable: return
        case .refused: release()
        case .sent(let clicks): release(); start(current, id: id, clicks: clicks, writing: current.answer == .keys)
        }
    }

    /// Sends the choice again after it was not delivered, on the same terms as the first send.
    func retry() {
        guard let failed = attempt, failed.failed else { return }
        let id = UUID()
        switch dispatch(failed.held, id: id, alreadyClicked: failed.clicks) {
        case .unavailable: return
        case .refused: endAttempt()
        case .sent(let clicks):
            start(failed.held, id: id, clicks: failed.clicks + clicks, writing: failed.held.answer == .keys)
        }
    }

    /// Releases the hold unless `Self.holds` says it survives this read of the screen, and ends an
    /// attempt once a screen newer than its send shows the dialog it answered closed or changed.
    /// `sequence` numbers the Host's screen; without it the read counts as newer. `conclusive` is false
    /// for a screen the parser could not read as a dialog or as none, which says nothing about whether
    /// the answer took.
    func keep(dialog: BlockedDialog?, layout: TerminalDialogLayout?, sequence: Int? = nil, conclusive: Bool = true) {
        if let sequence { seen = sequence }
        if conclusive, let attempt { observe(attempt, dialog: dialog, sequence: sequence) }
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

    func cancel() {
        release()
        endAttempt()
    }

    private func observe(_ attempt: Attempt, dialog: BlockedDialog?, sequence: Int?) {
        let left = attempt.held.dialog == nil || dialog?.fingerprint != attempt.held.dialog
        if attempt.writing {
            let latest = max((left ? attempt.closedAt : attempt.standingAt) ?? .min, sequence ?? .max)
            if left { self.attempt?.closedAt = latest } else { self.attempt?.standingAt = latest }
        } else if !attempt.isOlder(than: sequence) {
            if left { endAttempt() } else { self.attempt?.sawItStanding = true }
        }
    }

    private enum Dispatch {
        case unavailable
        case refused
        case sent(clicks: Int)
    }

    private func dispatch(_ current: Held, id: UUID, alreadyClicked: Int) -> Dispatch {
        guard let fresh = resolve(current.choice, current.dialog) else { return .unavailable }
        guard fresh.epoch == current.target.epoch else { return .refused }
        if current.answer == .keys {
            guard fresh.acceptedInput == current.target.acceptedInput else { return .refused }
            let typing = typeChoice(current.choice, current.dialog) { [weak self] outcome in self?.wrote(id, outcome) }
            return typing ? .sent(clicks: 0) : .unavailable
        }
        guard fresh.acceptedInput - current.target.acceptedInput <= alreadyClicked else { return .refused }
        deliver(fresh)
        return .sent(clicks: 1)
    }

    private func answerAtOnce(_ target: CmuxPaneAttach.MouseTarget, _ reading: Reading?) {
        if let reading, reading.answer == .keys {
            _ = typeChoice(reading.choice, reading.dialog) { _ in }
        } else {
            deliver(target)
        }
    }

    private func start(_ current: Held, id: UUID, clicks: Int, writing: Bool) {
        attempt = Attempt(id: id, held: current, clicks: clicks, since: seen, writing: writing)
        arm(id, after: writing ? writeLimit : deliveryDeadline)
        onChange()
    }

    private func arm(_ id: UUID, after wait: Duration) {
        timer?.cancel()
        timer = Task { [weak self] in
            guard (try? await Task.sleep(for: wait)) != nil else { return }
            self?.expire(id)
        }
    }

    /// The typing may still be running, so it is stopped and its outcome is unknown. Once it landed, only
    /// a conclusive screen newer than the acknowledgment that still shows the dialog says it did not take;
    /// without one, nothing is known.
    private func expire(_ id: UUID) {
        guard attempt?.id == id else { return }
        if attempt?.writing == true { stopTyping() }
        fail(id, attempt?.sawItStanding == true ? .notDelivered : .unconfirmed)
    }

    private func wrote(_ id: UUID, _ outcome: Writing) {
        guard attempt?.id == id, attempt?.writing == true else { return }
        switch outcome {
        case .sent(let fence):
            attempt?.writing = false
            if let closed = attempt?.closedAt, fence.map({ closed > $0 }) ?? true { return endAttempt() }
            if let standing = attempt?.standingAt, fence.map({ standing > $0 }) ?? true { attempt?.sawItStanding = true }
            attempt?.since = fence ?? seen
            arm(id, after: deliveryDeadline)
            onChange()
        case .notSent: fail(id, .notDelivered)
        case .unknown: fail(id, .unconfirmed)
        }
    }

    private func fail(_ id: UUID, _ failure: Failure) {
        guard attempt?.id == id else { return }
        timer?.cancel()
        attempt?.writing = false
        attempt?.failure = failure
        onChange()
    }

    private func endAttempt() {
        timer?.cancel()
        timer = nil
        guard attempt != nil else { return }
        if attempt?.writing == true { stopTyping() }
        attempt = nil
        onChange()
    }

    private func release() {
        guard held != nil else { return }
        hold(nil)
    }

    private func hold(_ next: Held?) {
        held = next
        if next != nil { endAttempt() }
        onChange()
    }
}

extension TerminalClickConfirmation.Attempt {
    fileprivate func isOlder(than sequence: Int?) -> Bool {
        guard let since, let sequence else { return false }
        return sequence <= since
    }
}
