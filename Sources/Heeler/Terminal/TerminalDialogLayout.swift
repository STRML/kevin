import Foundation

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
}

struct TerminalDialogLayout: Equatable {
    struct Target: Equatable {
        var choice: TerminalDialogChoice
        var row: Int
        var columns: Range<Int>
        var activationColumn: Int
    }
    let tracksMouse: Bool
    private(set) var targets: [Target] = []
    var keyTargets: [Target] { tracksMouse ? [] : targets }

    init(dialog: BlockedDialog, screen: ANSIScreen, viewport: [String],
         columns: Int, firstRow: Int, live: Bool, tracksMouse: Bool = false) {
        self.tracksMouse = tracksMouse
        guard live, columns > 0, firstRow >= 0, !dialog.terminalChoices.isEmpty else { return }
        // The host-loop grid and Ghostty paint arrive independently. A matching option alone
        // cannot distinguish two questions with the same Yes/No rows.
        for (local, visible) in viewport.enumerated() {
            let source = firstRow + local
            let expected: String
            if screen.rows.indices.contains(source) {
                guard let text = Self.visible(screen.rows[source], columns: columns) else { return }
                expected = text
            } else { expected = "" }
            guard Self.unpad(visible) == expected else { return }
        }
        var hiddenChoices: Set<TerminalDialogChoice> = []
        var encountered: Set<TerminalDialogChoice> = []
        for span in dialog.terminalChoices where screen.rows.indices.contains(span.row) {
            let local = span.row - firstRow
            let width = screen.rows[span.row].contentWidth
            let cells = span.columns ?? 0..<width
            let visible = viewport.indices.contains(local) && cells.lowerBound >= 0 && !cells.isEmpty
                && cells.upperBound <= min(columns, width)
            // A description on its own cannot identify a choice whose label the phone clipped.
            if encountered.insert(span.choice).inserted, !visible { hiddenChoices.insert(span.choice) }
            guard visible, !hiddenChoices.contains(span.choice),
                  (try? TerminalDialogAnswer.plan(span.choice, on: dialog)) != nil else { continue }
            var activationColumn = cells.lowerBound + cells.count / 2
            if tracksMouse, case .option(let ordinal) = span.choice, let option = dialog.option(ordinal),
               let word = option.label.split(whereSeparator: \.isWhitespace).first,
               let label = TerminalDialogSpan.label(String(word), on: screen.rows[span.row], choice: span.choice)?.columns,
               cells.contains(label.lowerBound) {
                activationColumn = label.lowerBound
            }
            targets.append(Target(choice: span.choice, row: local, columns: cells, activationColumn: activationColumn))
        }
    }

    func choice(row: Int, column: Int) -> TerminalDialogChoice? {
        targets.first { $0.row == row && $0.columns.contains(column) }?.choice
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
