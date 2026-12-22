import Foundation

/// Reads Claude Code's permission, plan, question and folder-trust dialogs
/// from a visible-screen read.
///
/// Claude draws a dialog in place of its input box: a rule, a bold title,
/// the request, numbered options and a footer of key hints. Colors carry
/// the roles that matter: option numbers, descriptions and hints in an
/// inactive color, the pointer and focused label in an accent color. Both
/// are taken from the screen rather than assumed, since themes change them.
/// Anything that does not fit a known dialog comes back as an excerpt for
/// the generic card, never as a guess.
enum ClaudeDialogParser {
    /// Claude's title for the page after several questions, as it draws it.
    /// The parser gives it as that page's title and progress, and the
    /// planner expects it after the last question, so it stays Claude's own
    /// English; the card shows its own words for the page.
    static let reviewPage = "Review your answers"

    static func parse(_ screen: ANSIScreen) -> DialogParseResult {
        if ClaudeInputBox.locate(in: screen) != nil { return .none }
        if let trust = ClaudeTrustDialogReader.read(screen) { return trust }
        guard let block = ClaudeOptionBlock(screen: screen) else {
            return ClaudeLooseDialogReader.read(screen)
        }
        return ClaudeDialogReader(screen: screen, block: block).read()
    }
}

/// The nonblocking AbovePrompt offer from Claude's built-in "You should know" plugin.
struct ClaudeHeadsUp: Equatable, Sendable {
    struct Option: Equatable, Sendable {
        let digit: String
        let label: String
        let row: Int
        let columns: Range<Int>
    }

    let heading: String
    let text: String
    let options: [Option]

    static func read(_ screen: ANSIScreen) -> Self? {
        guard let box = ClaudeInputBox.locate(in: screen), box.glyph == "❯", box.topRule > 0 else { return nil }
        var index = box.topRule - 1
        if screen.rows[index].isBlank { index -= 1 }
        var options: [Option] = []
        while index >= 0, let row = readOptions(screen.rows[index]) {
            options.insert(contentsOf: row, at: 0)
            index -= 1
        }
        let digits = options.map(\.digit)
        guard [["1", "2", "0"], ["1", "2", "3", "0"], ["1", "2", "4", "0"],
               ["1", "2", "3", "4", "0"]].contains(digits) else { return nil }
        var lines: [String] = []
        while index >= 0 {
            let row = screen.rows[index]
            for heading in ["Heads up", "You should know"] {
                let prefix = "✦ \(heading) ·"
                if row.trimmedText.hasPrefix(prefix), let start = row.indent,
                   row.run(at: start + TerminalCellWidth.width(of: "✦ "))?.style.isDim == true {
                    let first = row.trimmedText.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                    if !first.isEmpty { lines.insert(first, at: 0) }
                    guard !lines.isEmpty else { return nil }
                    return Self(heading: heading, text: lines.joined(separator: " "), options: options)
                }
            }
            guard !row.isBlank, (row.indent ?? 0) >= 2 else { return nil }
            lines.insert(row.trimmedText, at: 0)
            index -= 1
        }
        return nil
    }

    private static let labels = [
        "1": ["Learn more"], "2": ["Knew this already"], "3": ["What is this", "Return to topic"],
        "4": ["Disable", "Press again to disable"], "0": ["Dismiss"]
    ]

    private static func readOptions(_ row: ScreenRow) -> [Option]? {
        let line = ScreenRow.normalizedSpaces(row.text)
        var tail = line[...]
        var options: [Option] = []
        while true {
            tail = tail.drop(while: \.isWhitespace)
            guard let key = tail.first else { break }
            let digit = String(key)
            let column = TerminalCellWidth.width(of: line[..<tail.startIndex])
            guard let choices = labels[digit], tail.hasPrefix("\(digit):"),
                  row.run(at: column)?.style.foreground != nil else { return nil }
            tail = tail.dropFirst(2).drop(while: \.isWhitespace)
            guard let label = choices.first(where: { tail.hasPrefix($0) }) else { return nil }
            tail = tail.dropFirst(label.count)
            guard tail.first?.isWhitespace != false else { return nil }
            let end = TerminalCellWidth.width(of: line[..<tail.startIndex])
            options.append(Option(digit: digit, label: label, row: row.index, columns: column..<end))
        }
        return options.isEmpty ? nil : options
    }

    struct DeliveryUnknown: LocalizedError {
        var errorDescription: String? { String(localized: "Answer stopped. Check the terminal before trying again.") }
    }

    @MainActor static func feedback(for error: any Error) -> String {
        (error as? DeliveryUnknown)?.errorDescription ?? (error as? HerdrCoreChatTyping.Refusal)?.message
            ?? BlockedCardStore.changedMessage
    }

    struct Shown: Equatable, Sendable {
        let offer: ClaudeHeadsUp
        let run: UUID
        let localWrites: Int

        static func read(_ screen: ANSIScreen) -> Self? {
            guard let stamp = screen.cmuxDialogRead, stamp.showsLiveRows, stamp.holder.program == .claude,
                  let run = screen.claudeRun, let offer = ClaudeHeadsUp.read(screen) else { return nil }
            return Self(offer: offer, run: run, localWrites: stamp.localWrites)
        }

        @discardableResult
        func send(_ digit: String, io: BlockedScreenIO, fenced: Bool = false, current: @escaping @MainActor @Sendable () -> Bool) async throws -> CmuxAnswerFence? {
            guard localWrites >= 0, offer.options.contains(where: { $0.digit == digit }),
                  let sendDigit = io.sendHeadsUpDigit else { throw TransportError.cancelled }
            let first = try await io.readScreen()
            let authorized: @MainActor @Sendable (ANSIScreen) -> Bool = { screen in
                !Task.isCancelled && current() && screen.claudeRun == run && ClaudeHeadsUp.read(screen) == offer
                    && InputBoxStateDetector.detect(screen, program: .claude).isSendable
            }
            guard let stamp = first.cmuxDialogRead, stamp.holder.program == .claude,
                  stamp.showsLiveRows, stamp.localWrites == localWrites, await authorized(first)
            else { throw TransportError.cancelled }
            do {
                if fenced, let writeAnswer = io.writeAnswer {
                    return try await writeAnswer(.keys([digit]), { screen in
                        guard screen.cmuxDialogRead == stamp else { return false }
                        return await authorized(screen)
                    }, authorized)
                }
                try await sendDigit(digit, stamp, authorized)
                return nil
            } catch let error where error is TerminalAttachInputError || error is HerdrCoreChatTyping.Refusal {
                throw error
            } catch {
                throw DeliveryUnknown()
            }
        }
    }
}

/// Claude's prompt: one or more input rows between two full-width rules,
/// the first starting with `❯` (or `!` in shell mode) and a blank at column
/// 0, on no background. Past prompts in the history carry a background.
struct ClaudeInputBox: Sendable, Hashable {
    let topRule: Int
    let inputRows: Range<Int>
    let bottomRule: Int
    let glyph: Character

    static func locate(in screen: ANSIScreen) -> ClaudeInputBox? {
        let rows = screen.rows
        let minimumWidth = max(8, screen.columns - 4)
        for bottom in rows.indices.reversed() where isBoxRule(rows[bottom], minimumWidth: minimumWidth) {
            var row = bottom - 1
            while row > 0, bottom - row <= 30 {
                if isBoxRule(rows[row], minimumWidth: minimumWidth) { break }
                if let glyph = promptGlyph(rows[row]), isBoxRule(rows[row - 1], minimumWidth: minimumWidth) {
                    return ClaudeInputBox(topRule: row - 1, inputRows: row..<bottom, bottomRule: bottom, glyph: glyph)
                }
                row -= 1
            }
        }
        return nil
    }

    /// A full-width `─` rule from column 0. The top rule may carry the
    /// session's name (`──── create-and-verify-probe-file ─`).
    static func isBoxRule(_ row: ScreenRow, minimumWidth: Int) -> Bool {
        row.indent == 0 && row.contentWidth >= minimumWidth && DialogRowScanner.isLabeledRule(row.trimmedText, of: "─")
    }

    private static func promptGlyph(_ row: ScreenRow) -> Character? {
        let characters = Array(row.text.prefix(2))
        guard characters.count == 2, characters[0] == "❯" || characters[0] == "!",
            ScreenRow.isBlank(characters[1]), row.runs.first?.style.background == nil,
            DialogRowScanner.numberedOption(in: row, pointer: "❯") == nil
        else { return nil }
        return characters[0]
    }
}

/// The numbered options nearest the bottom of the screen: rows 1…N whose
/// numbers share one color, with no blank row between them. Numbers in a
/// plan or a reply carry no color, so they never join the block.
private struct ClaudeOptionBlock {
    let rows: [NumberedOptionRow]
    /// The color of option numbers, descriptions and hints.
    let inactive: ScreenColor
    /// The color of the pointer and the focused label.
    let accent: ScreenColor?

    init?(screen: ANSIScreen) {
        let numbered = screen.rows.compactMap { DialogRowScanner.numberedOption(in: $0, pointer: "❯") }
            .filter { $0.numberStyle.foreground != nil }
        guard let last = numbered.last, let color = last.numberStyle.foreground else { return nil }
        var block = [last]
        for candidate in numbered.dropLast().reversed() {
            guard let first = block.first, first.number > 1, candidate.number == first.number - 1,
                candidate.numberStyle.foreground == color,
                !screen.rows[(candidate.rowIndex + 1)..<first.rowIndex].contains(where: \.isBlank)
            else { break }
            block.insert(candidate, at: 0)
        }
        rows = block
        inactive = color
        accent = block.lazy.compactMap { option -> ScreenColor? in
            guard let column = option.pointerColumn else { return nil }
            return screen.rows[option.rowIndex].run(at: column)?.style.foreground
        }.first
    }
}

/// What a row's runs say once split into the parts an option row has.
private struct OptionRowReading {
    var label = ""
    /// The label is drawn in the inactive color: an empty text field's
    /// placeholder.
    var labelIsInactive = false
    var detail: String?
    /// A text field with the cursor in it.
    var field: FieldText?
    /// `No` in `No, and tell Claude…`: the row Tab turned into a note field.
    var feedbackLabel: String?
    var droppedResidue = false
    /// The label ended in ` ✔`: the answer chosen earlier.
    var isMarkedChosen = false
}

/// The content of a text field as drawn.
enum FieldText: Sendable, Hashable {
    case placeholder(String)
    case typed(String)

    var inputRowState: InputRowState {
        switch self {
        case .placeholder(let text): .placeholder(text)
        case .typed(let text): .text(text)
        }
    }

    /// Reads a field whose runs include the reverse-video cursor cell. An
    /// empty field shows its placeholder as the cursor cell followed by dim
    /// text (`{rev}T{dim}ype something.`); typed text sits around the
    /// cursor, which follows it as a blank cell when it is at the end.
    static func read(_ runs: [ScreenRun]) -> FieldText {
        guard let cursor = runs.firstIndex(where: \.style.isReverse) else {
            let text = ScreenRow.normalizedSpaces(runs.map(\.text).joined()).trimmingCharacters(in: .whitespaces)
            let visible = runs.filter { !DialogRowScanner.isBlank($0) }
            if !visible.isEmpty, visible.allSatisfy(\.style.isDim) { return .placeholder(text) }
            return .typed(text)
        }
        let before = runs[..<cursor].map(\.text).joined()
        let after = runs[(cursor + 1)...]
        let afterVisible = after.filter { !DialogRowScanner.isBlank($0) }
        let cursorText = runs[cursor].text
        if before.trimmingCharacters(in: .whitespaces).isEmpty {
            if afterVisible.isEmpty, cursorText.allSatisfy(ScreenRow.isBlank) { return .placeholder("") }
            if !afterVisible.isEmpty, afterVisible.allSatisfy(\.style.isDim) {
                let text = cursorText + after.map(\.text).joined()
                return .placeholder(ScreenRow.normalizedSpaces(text).trimmingCharacters(in: .whitespaces))
            }
        }
        let text = before + cursorText + after.map(\.text).joined()
        return .typed(ScreenRow.normalizedSpaces(text).trimmingCharacters(in: .whitespaces))
    }
}

/// An option while its rows are being read.
private struct OptionDraft {
    var number: Int?
    var rowIndex: Int
    var continuationRows: [Int] = []
    var labelColumn: Int
    var isFocused: Bool
    var isChecked: Bool?
    var label: String
    var labelIsInactive: Bool
    var detail: String?
    var field: FieldText?
    var isFeedback = false
    var droppedResidue = false
    var isButton = false
    var isChat = false
    /// The last row that added to the label or field, for join decisions.
    var lastRow: ScreenRow
    /// A row the reader could not place, such as label text after an
    /// inline description.
    var hasStrayRow = false
}

/// The footer's key hints, `<key> to <action>` joined with ` · `.
private struct ClaudeFooter {
    let rows: [ScreenRow]
    let hints: [(key: String, action: String)]
    /// Parts that are not hints, such as the plan file's path.
    let extras: [String]

    init(rows: [ScreenRow]) {
        self.rows = rows
        let text = rows.map(\.trimmedText).joined(separator: " ")
        var hints: [(key: String, action: String)] = []
        var extras: [String] = []
        for part in text.components(separatedBy: " · ") {
            let part = part.trimmingCharacters(in: .whitespaces)
            if let range = part.range(of: " to ") {
                hints.append((String(part[..<range.lowerBound]), String(part[range.upperBound...])))
            } else if !part.isEmpty {
                extras.append(part)
            }
        }
        self.hints = hints
        self.extras = extras
    }

    /// `n to add notes`, which only a question with previews shows.
    var opensNotes: Bool {
        hints.contains { $0.key == "n" && $0.action.hasPrefix("add notes") }
    }

    /// A hint that binds an action the planner relies on to a key other
    /// than Claude's default: the user remapped it, so the planned keys
    /// would not do what the card says.
    var rebinding: String? {
        for hint in hints {
            let key = hint.key.lowercased()
            let rebound =
                switch hint.action.lowercased() {
                case "cancel": key != "esc"
                case "amend": key != "tab"
                case "select", "confirm": key != "enter"
                case "navigate": !(key.contains("↑") || key.contains("arrow"))
                default: false
                }
            if rebound { return "\(hint.key) to \(hint.action)" }
        }
        return nil
    }
}

/// The tab bar over a question (`←  ☐ Colors  ☐ Size  ✔ Submit  →`) or the
/// header chip over a single one (` ☐ 选择`).
private struct QuestionTabs {
    /// Question headers in order, without the Submit tab.
    var headers: [String] = []
    /// The highlighted tab's label.
    var active: String?

    init(headers: [String], active: String?) {
        self.headers = headers
        self.active = active
    }

    init?(row: ScreenRow) {
        let glyphs: Set<Character> = ["☐", "☒", "✔"]
        if row.text.contains(where: glyphs.contains) {
            var tabs: [(label: String, glyph: Character, isActive: Bool)] = []
            for run in row.runs {
                let highlighted = run.style.background != nil || run.style.isReverse
                for character in run.text {
                    if glyphs.contains(character) {
                        tabs.append(("", character, highlighted))
                    } else if character == "←" || character == "→" {
                        continue
                    } else if let last = tabs.indices.last {
                        tabs[last].label.append(character)
                        if highlighted, !ScreenRow.isBlank(character) { tabs[last].isActive = true }
                    }
                }
            }
            let cleaned = tabs.map { (label: $0.label.trimmingCharacters(in: .whitespaces), glyph: $0.glyph, isActive: $0.isActive) }
            guard !cleaned.isEmpty, cleaned.allSatisfy({ !$0.label.isEmpty }) else { return nil }
            headers = cleaned.filter { !($0.glyph == "✔" && $0.label == "Submit") }.map(\.label)
            active = cleaned.first(where: \.isActive)?.label ?? (cleaned.count == 1 ? cleaned.first?.label : nil)
            return
        }

        // Claude Code 2.1.34x multi-tab Ask header without checkbox glyphs:
        // `Ask  [Worktrees]   Phone checks    Submit`
        guard let askTabs = Self.parseAskTabs(row: row) else { return nil }
        headers = askTabs.headers
        active = askTabs.active
    }

    private static func parseAskTabs(row: ScreenRow) -> (headers: [String], active: String?)? {
        let raw = ScreenRow.normalizedSpaces(row.text)
        guard let start = raw.firstIndex(where: { !ScreenRow.isBlank($0) }) else { return nil }
        let afterStart = raw[start...]
        guard afterStart.hasPrefix("Ask"),
              afterStart.count > 3,
              !afterStart.hasPrefix("Ask · ")
        else { return nil }
        let afterAsk = afterStart.dropFirst(3)
        guard let firstChar = afterAsk.first, ScreenRow.isBlank(firstChar) else { return nil }

        // Split remaining text into tab segments separated by 2+ spaces.
        var segments: [(label: String, isActive: Bool)] = []
        var current = ""
        var currentActive = false
        var spaceRun = 0
        var column = TerminalCellWidth.width(of: raw[..<afterAsk.startIndex])

        func flush() {
            let trimmed = current
                .trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"\s*[✓✔]$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                segments.append((trimmed, currentActive))
            }
            current = ""
            currentActive = false
        }

        for char in afterAsk {
            let charWidth = TerminalCellWidth.width(of: String(char))
            if char == "←" || char == "→" {
                flush()
                spaceRun = 0
                column += charWidth
                continue
            }
            if ScreenRow.isBlank(char) {
                spaceRun += 1
                if spaceRun >= 2 {
                    flush()
                } else if !current.isEmpty {
                    current.append(" ")
                }
            } else {
                spaceRun = 0
                current.append(char)
                if let style = row.run(at: column)?.style, style.background != nil || style.isReverse {
                    currentActive = true
                }
            }
            column += charWidth
        }
        flush()

        guard segments.count >= 2 else { return nil }
        let cleanedHeaders = segments.filter { $0.label != "Submit" }.map(\.label)
        guard !cleanedHeaders.isEmpty else { return nil }
        let activeLabel = segments.first(where: \.isActive)?.label
        return (cleanedHeaders, activeLabel)
    }
}

private struct ClaudeDialogReader {
    let screen: ANSIScreen
    let block: ClaudeOptionBlock

    private var rows: [ScreenRow] { screen.rows }
    private var columns: Int { screen.columns }
    private var fullWidth: Int { max(8, columns - 4) }

    /// Dialogs whose title Heeler knows, keyed by the bold title.
    private static let permissionTitles: [String: BlockedDialogKind] = [
        "Bash command": .claudeBash, "Edit file": .claudeFileEdit, "Create file": .claudeFileCreate,
        "Read file": .claudeFileRead, "Fetch": .claudeFetch,
        "Network request outside of sandbox": .claudeFetch,
    ]
    private static let planQuestionPrefix = "Claude has written up a plan"

    func read() -> DialogParseResult {
        guard let firstOption = block.rows.first else { return .none }
        let firstRow = firstOption.rowIndex
        guard firstOption.number == 1 else {
            return unrecognized(from: nil, String(localized: "The options do not start at 1, so the list may be scrolled."))
        }
        guard let top = topRule(above: firstRow) else {
            if let clipped = clippedQuestion(firstOption: firstRow) { return clipped }
            return unrecognized(from: nil, String(localized: "The top of the dialog is off screen."))
        }
        guard let headerRow = (top + 1..<firstRow).first(where: { !rows[$0].isBlank }) else {
            return unrecognized(from: top, String(localized: "The dialog has no title."))
        }
        let header = rows[headerRow]
        if let tabs = QuestionTabs(row: header) {
            let result = readQuestion(top: top, titleStart: headerRow + 1, tabs: tabs, firstOption: firstRow)
            guard case .dialog(var dialog) = result else { return result }
            if tabs.headers.count > 1 || header.text.contains("✔") || header.text.contains("Submit") {
                dialog.terminalChoices += (tabs.headers + ["Submit"]).compactMap {
                    TerminalDialogSpan.label($0, on: header, choice: .tab($0))
                }
            }
            return .dialog(dialog)
        }
        if header.trimmedText.hasPrefix(Self.planQuestionPrefix) {
            return readPlan(lowerRule: top, questionRow: headerRow, firstOption: firstRow)
        }
        let title = Self.title(of: header)
        if title.text == "Ask", let topic = title.suffix?.trimmingCharacters(in: .whitespaces), !topic.isEmpty {
            return readQuestion(
                top: top, titleStart: headerRow + 1, tabs: QuestionTabs(headers: [topic], active: topic),
                firstOption: firstRow)
        }
        let headerTrimmed = header.trimmedText
        if headerTrimmed.hasPrefix("Ask · ") {
            let topic = headerTrimmed.dropFirst("Ask · ".count).trimmingCharacters(in: .whitespaces)
            if !topic.isEmpty {
                return readQuestion(
                    top: top, titleStart: headerRow + 1, tabs: QuestionTabs(headers: [topic], active: topic),
                    firstOption: firstRow)
            }
        }
        guard let kind = Self.permissionTitles[title.text] else {
            guard !title.text.isEmpty else { return unrecognized(from: top, String(localized: "The dialog's title could not be read.")) }
            return unrecognized(from: top, String(localized: "Kevin does not know the dialog \u{201C}\(title.text)\u{201D}."))
        }
        return readPermission(
            kind: kind, top: top, titleRow: headerRow, title: title, firstOption: firstRow)
    }

    // MARK: Kinds

    private func readPermission(
        kind: BlockedDialogKind, top: Int, titleRow: Int, title: (text: String, suffix: String?, position: String?),
        firstOption: Int
    ) -> DialogParseResult {
        guard let scan = scanOptions(from: firstOption, isQuestionPage: false) else {
            return unrecognized(from: top, String(localized: "The rows after the options are not a footer."))
        }
        if let problem = scan.problem { return unrecognized(from: top, problem, scan: scan) }
        var options: [DialogOption] = []
        for (index, draft) in scan.drafts.enumerated() {
            let (label, shortcut) = DialogRowScanner.splitShortcut(draft.label)
            guard !draft.labelIsInactive, let role = DialogRowScanner.permissionRole(for: label, shortcut: shortcut)
            else {
                return unrecognized(
                    from: top,
                    String(localized: "Option \(draft.number ?? index + 1) reads \u{201C}\(label)\u{201D}, which is not a label Kevin knows."),
                    scan: scan)
            }
            if draft.field != nil, !draft.isFeedback {
                return unrecognized(
                    from: top, String(localized: "Option \(index + 1) is a text field Kevin does not expect here."),
                    scan: scan)
            }
            options.append(
                DialogOption(
                    ordinal: index + 1, number: draft.number, label: label, detail: draft.detail, shortcut: shortcut,
                    role: role, isFocused: draft.isFocused, input: draft.field?.inputRowState))
        }
        guard options.contains(where: { $0.role == .decline }), options.contains(where: { $0.role != .decline })
        else { return unrecognized(from: top, String(localized: "The dialog lacks a Yes or a No option."), scan: scan) }

        let sections = bodySections(from: titleRow + 1, to: firstOption)
        var subject = DialogSubject()
        var body: [String] = []
        let description = sections.before.joined(separator: " ")
        if !description.isEmpty { body.append(description) }
        switch kind {
        case .claudeBash:
            let command = joinRows(sections.content)
            let matchCommand =
                command.hasSuffix("…") ? String(command.dropLast()).trimmingCharacters(in: .whitespaces) : command
            subject.command = matchCommand.isEmpty ? nil : matchCommand
            subject.commandDescription = description.isEmpty ? nil : description
            if !command.isEmpty { body.append(command) }
        case .claudeFetch:
            subject.host = description.components(separatedBy: " from ").last.map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            for entry in labeledEntries(sections.content, labels: ["url:", "prompt:", "host:"]) {
                body.append(entry)
                let lowered = entry.lowercased()
                if lowered.hasPrefix("url:") {
                    subject.url = entry.dropFirst(4).trimmingCharacters(in: .whitespaces)
                } else if lowered.hasPrefix("prompt:") {
                    subject.prompt = entry.dropFirst(7).trimmingCharacters(in: .whitespaces)
                } else if lowered.hasPrefix("host:") {
                    subject.host = entry.dropFirst(5).trimmingCharacters(in: .whitespaces)
                }
            }
        case .claudeFileRead:
            // `Read(<path>)`, a long path wrapped at the screen's edge.
            let call = sections.content.isEmpty ? description : joinRows(sections.content)
            if !sections.content.isEmpty, !call.isEmpty { body.append(call) }
            if call.hasPrefix("Read("), call.hasSuffix(")") {
                subject.filePath = String(call.dropFirst("Read(".count).dropLast())
            } else {
                subject.filePath = call.isEmpty ? nil : call
            }
        default:
            let changes = sections.content.map(\.trimmedText).filter { !$0.isEmpty }
            subject.filePath = description.isEmpty ? nil : description
            subject.changeLines = changes
            body.append(contentsOf: changes)
        }
        body.append(contentsOf: sections.after)
        return dialog(
            kind: kind, title: title.text, sourceSuffix: title.suffix, positionLabel: title.position, body: body,
            progress: nil, options: options, top: top, scan: scan, subject: subject)
    }

    private func readPlan(lowerRule: Int, questionRow: Int, firstOption: Int) -> DialogParseResult {
        guard let scan = scanOptions(from: firstOption, isQuestionPage: false) else {
            return unrecognized(from: lowerRule, String(localized: "The rows after the options are not a footer."))
        }
        if let problem = scan.problem { return unrecognized(from: lowerRule, problem, scan: scan) }
        var options: [DialogOption] = []
        for (index, draft) in scan.drafts.enumerated() {
            let isLast = index == scan.drafts.count - 1
            if isLast {
                // The last row is the "keep planning" field: its placeholder
                // until the user types into it.
                let field = draft.field ?? (draft.labelIsInactive ? .placeholder(draft.label) : .typed(draft.label))
                let label =
                    if case .placeholder(let text) = field, !text.isEmpty { text } else { String(localized: "Tell Claude what to change") }
                options.append(
                    DialogOption(
                        ordinal: index + 1, number: draft.number, label: label, detail: draft.detail, role: .otherText,
                        isFocused: draft.isFocused, input: field.inputRowState))
                continue
            }
            let (label, shortcut) = DialogRowScanner.splitShortcut(draft.label)
            guard draft.field == nil, !draft.labelIsInactive,
                let role = DialogRowScanner.permissionRole(for: label, shortcut: shortcut)
            else {
                return unrecognized(
                    from: lowerRule,
                    String(localized: "Option \(draft.number ?? index + 1) reads \u{201C}\(label)\u{201D}, which is not a label Kevin knows."),
                    scan: scan)
            }
            options.append(
                DialogOption(
                    ordinal: index + 1, number: draft.number, label: label, detail: draft.detail, shortcut: shortcut,
                    role: role, isFocused: draft.isFocused))
        }
        guard options.count >= 2 else {
            return unrecognized(from: lowerRule, String(localized: "The plan dialog has too few options."), scan: scan)
        }

        let question = paragraphs(in: questionRow..<firstOption).joined(separator: " ")
        let upper = planUpperBox(above: lowerRule)
        var subject = DialogSubject()
        subject.planFilePath = scan.footer?.extras.last { $0.contains("/") }
        let body = upper.planRows + (question.isEmpty ? [] : [question])
        return dialog(
            kind: .claudePlan, title: upper.title ?? question, sourceSuffix: nil, positionLabel: nil, body: body,
            progress: nil, options: options, top: upper.top ?? lowerRule, scan: scan, subject: subject)
    }

    private static let previewsReason = String(localized: "Kevin could not read this question's previews.")

    /// Claude 2.1.333 clips an oversized question above the options. Its tab and top
    /// rule are gone. Require the quoted fragment, the complete single-select controls
    /// and Claude's overflow indicator immediately before its default key hints.
    private func clippedQuestion(firstOption: Int) -> DialogParseResult? {
        guard firstOption >= 3, rows[firstOption - 1].isBlank else { return nil }
        let quoted = rows[..<(firstOption - 1)]
        guard quoted.allSatisfy({ row in
            let text = withoutQuoteBar(row)
            return row.indent == 0 && text.text != row.text && isBoldRow(text)
        }), quoted.last?.trimmedText.hasSuffix("…") == true else { return nil }
        guard let marker = rows[(firstOption + 1)...].first(where: {
            $0.trimmedText.wholeMatch(of: /↑ [1-9][0-9]* more lines?/) != nil
        }) else { return nil }

        let result = readQuestion(top: 0, titleStart: 0, tabs: nil, firstOption: firstOption, clippedAt: marker.index)
        guard let question = result.dialog, question.kind == .claudeQuestion,
              question.focus.focusedOrdinal != nil, question.options.count >= 3,
              question.options.dropLast(2).allSatisfy({ $0.role == .answer && $0.isChecked == nil }) else { return nil }
        return result
    }

    private func readQuestion(
        top: Int, titleStart: Int, tabs: QuestionTabs?, firstOption: Int, clippedAt: Int? = nil
    ) -> DialogParseResult {
        let titleRows = (titleStart..<firstOption)
            .drop { withoutQuoteBar(rows[$0]).isBlank }
            .prefix { !withoutQuoteBar(rows[$0]).isBlank }
        // Claude Code 2.1.330 draws a question that wraps with a quote bar.
        let title = joinRows(titleRows.map { withoutQuoteBar(rows[$0]) })
        let isReview = title == ClaudeDialogParser.reviewPage || tabs?.active == "Submit"
        if !isReview, let tabs, let column = previewBoxColumn(in: rows[firstOption]) {
            return readPreviewQuestion(top: top, tabs: tabs, title: title, firstOption: firstOption, boxColumn: column)
        }
        guard let scan = scanOptions(from: firstOption, isQuestionPage: !isReview, clippedAt: clippedAt) else {
            // The notes hint names the preview layout, whose box this read
            // did not find.
            if rows[firstOption...].contains(where: { $0.text.contains("to add notes") }) {
                return unrecognized(from: top, Self.previewsReason, offersDigits: false)
            }
            return unrecognized(from: top, String(localized: "The rows after the options are not a footer."))
        }
        if let problem = scan.problem { return unrecognized(from: top, problem, scan: scan) }
        if let footer = scan.footer, footer.opensNotes {
            // The preview layout: digits only move focus there.
            return unrecognized(from: top, Self.previewsReason, scan: scan, offersDigits: false)
        }
        var subject = DialogSubject()
        subject.questionHeaders = tabs?.headers ?? []
        subject.clippedQuestionIndicator = clippedAt.map { rows[$0].trimmedText }

        if isReview {
            var options: [DialogOption] = []
            for (index, draft) in scan.drafts.enumerated() {
                let role: DialogOptionRole? =
                    switch draft.label {
                    case "Submit answers": .submit
                    case "Cancel": .cancel
                    default: nil
                    }
                guard let role, draft.field == nil else {
                    return unrecognized(
                        from: top,
                        String(localized: "The review page offers \u{201C}\(draft.label)\u{201D}, which Kevin does not know."),
                        scan: scan)
                }
                options.append(
                    DialogOption(
                        ordinal: index + 1, number: draft.number, label: draft.label, role: role,
                        isFocused: draft.isFocused))
            }
            let reviewStart = title == ClaudeDialogParser.reviewPage
                ? (titleRows.last.map { $0 + 1 } ?? titleStart)
                : titleStart
            let bodyRows = reviewStart..<firstOption
            let body = bodyRows.map { withoutQuoteBar(rows[$0]).trimmedText }.filter { !$0.isEmpty }
            subject.reviewAnswers = reviewAnswers(in: bodyRows)
            // Claude's own title, which the planner's page check expects;
            // the card names the page in the user's language.
            return dialog(
                kind: .claudeQuestionReview, title: ClaudeDialogParser.reviewPage, sourceSuffix: nil,
                positionLabel: nil, body: body, progress: ClaudeDialogParser.reviewPage, options: options, top: top,
                scan: scan, subject: subject)
        }

        guard !title.isEmpty else { return unrecognized(from: top, String(localized: "The question's text is not on screen."), scan: scan) }
        // The last numbered option before the rule is "Type something":
        // its placeholder until the user types into it.
        let numberedBeforeRule = scan.drafts.filter { $0.number != nil && !$0.isChat }
        let otherIndex = scan.drafts.lastIndex { $0.number != nil && !$0.isChat }
        let isMultiSelect = numberedBeforeRule.contains { $0.isChecked != nil } && scan.drafts.contains(where: \.isButton)
        var options: [DialogOption] = []
        for (index, draft) in scan.drafts.enumerated() {
            let ordinal = index + 1
            if index == otherIndex {
                let field = draft.field ?? (draft.labelIsInactive ? .placeholder(draft.label) : .typed(draft.label))
                let label =
                    if case .placeholder(let text) = field, !text.isEmpty {
                        text
                    } else {
                        isMultiSelect ? String(localized: "Type something") : String(localized: "Type something.")
                    }
                options.append(
                    DialogOption(
                        ordinal: ordinal, number: draft.number, label: label, detail: draft.detail, role: .otherText,
                        isFocused: draft.isFocused, isChecked: isMultiSelect ? (draft.isChecked ?? false) : draft.isChecked,
                        input: field.inputRowState))
                continue
            }
            if draft.field != nil || draft.droppedResidue && draft.label.isEmpty {
                return unrecognized(from: top, String(localized: "Option \(ordinal) could not be read."), scan: scan)
            }
            let role: DialogOptionRole = draft.isButton ? .next : draft.isChat ? .chat : .answer
            options.append(
                DialogOption(
                    ordinal: ordinal, number: draft.number, label: draft.label, detail: draft.detail, role: role,
                    isFocused: draft.isFocused,
                    isChecked: role == .answer ? (isMultiSelect ? (draft.isChecked ?? false) : draft.isChecked) : nil))
        }
        guard options.contains(where: { $0.role == .answer }) else {
            return unrecognized(from: top, String(localized: "The question has no answers Kevin can read."), scan: scan)
        }
        subject.question = title
        let bodyStart = titleRows.last.map { $0 + 1 } ?? titleStart
        let questionBody: [String] = bodyStart < firstOption
            ? paragraphs(in: bodyStart..<firstOption, unquoting: true)
            : []
        return dialog(
            kind: .claudeQuestion, title: title, sourceSuffix: nil, positionLabel: nil, body: questionBody,
            progress: tabs?.active, options: options, top: top, scan: scan, subject: subject)
    }

    // MARK: Previews

    /// The column of the box Claude Code draws beside a question's options
    /// for the focused one's preview (2.1.301 on). Its top border starts on
    /// the first option's row.
    private func previewBoxColumn(in row: ScreenRow) -> Int? {
        var column = 0
        for character in row.text {
            if character == "┌" {
                let border = row.text(from: column).trimmingCharacters(in: .whitespaces)
                let isBorder = border.count > 2 && border.last == "┐" && border.dropFirst().dropLast().allSatisfy { $0 == "─" }
                return isBorder ? column : nil
            }
            column += TerminalCellWidth.width(of: character)
        }
        return nil
    }

    /// A question whose options have previews. The options keep to the
    /// left of a box that holds the focused one's preview, under it comes
    /// the question's notes field, and `Chat about this` follows a rule
    /// without a number. A digit only moves the focus and Enter answers, so
    /// a read that fails here offers the key pad alone.
    private func readPreviewQuestion(
        top: Int, tabs: QuestionTabs, title: String, firstOption: Int, boxColumn: Int
    ) -> DialogParseResult {
        func unreadable(_ scan: OptionScan? = nil) -> DialogParseResult {
            unrecognized(from: top, Self.previewsReason, scan: scan, offersDigits: false)
        }
        let innerRule = (firstOption + 1..<rows.count).first {
            rows[$0].indent == 0 && DialogRowScanner.isRule(rows[$0], of: "─", minimumWidth: fullWidth)
        }
        guard let innerRule, !title.isEmpty else { return unreadable() }

        // The options, each row cut at the box.
        var drafts: [OptionDraft] = []
        var numbered = block.rows[...]
        var optionsEnded = false
        for index in firstOption..<innerRule {
            let left = clipped(rows[index], before: boxColumn)
            if let next = numbered.first, next.rowIndex == index {
                guard !optionsEnded else { return unreadable() }
                drafts.append(readNumbered(next, in: left, isQuestionPage: false, isChat: false))
                numbered = numbered.dropFirst()
            } else if left.isBlank {
                optionsEnded = true
            } else if !optionsEnded, var last = drafts.popLast(), let indent = left.indent,
                indent >= last.labelColumn - 1, !isInactiveRow(left)
            {
                // A wrapped label, a cell left of where the label began.
                last.label = DialogRowScanner.join(
                    last.label, left.trimmedText, wrap: .claude, previousRow: last.lastRow, columns: boxColumn,
                    boxColumn: last.labelColumn)
                last.continuationRows.append(left.index)
                last.lastRow = left
                drafts.append(last)
            } else {
                return unreadable()
            }
        }
        guard numbered.isEmpty, !drafts.isEmpty,
            drafts.allSatisfy({ $0.field == nil && !$0.labelIsInactive && !$0.droppedResidue && !$0.label.isEmpty })
        else { return unreadable() }

        // The box: the preview's lines between its borders.
        var lines: [String] = []
        var cutNote: String?
        var bottom: Int?
        for index in (firstOption + 1)..<innerRule {
            let text = rightText(of: rows[index], from: boxColumn)
            guard let first = text.first, let last = text.last, text.count > 1 else { return unreadable() }
            if first == "└", last == "┘" {
                bottom = index
                break
            }
            if first == "├", last == "┤" {
                // `├─── ✂ ─── 60 lines hidden ┤`
                guard text.contains("✂") else { return unreadable() }
                cutNote = text.filter { !"├┤─✂".contains($0) }.trimmingCharacters(in: .whitespaces)
                continue
            }
            guard first == "│", last == "│", cutNote == nil else { return unreadable() }
            var line = text.dropFirst().dropLast()
            if line.first == " " { line = line.dropFirst() }
            while line.last == " " { line = line.dropLast() }
            lines.append(String(line))
        }
        guard let bottom else { return unreadable() }
        if lines == ["No preview available"] { lines = [] }

        // The notes under the box, wrapped rows hanging under their text.
        let label = "Notes:"
        var notesRuns: [ScreenRun] = []
        var notesRows: [String] = []
        var notesEnded = false
        for index in (bottom + 1)..<innerRule {
            let text = rightText(of: rows[index], from: boxColumn)
            if text.isEmpty {
                notesEnded = !notesRows.isEmpty
                continue
            }
            guard !notesEnded else { return unreadable() }
            let isFirst = notesRows.isEmpty
            guard text.hasPrefix(label) == isFirst else { return unreadable() }
            let from = isFirst ? boxColumn + label.count : boxColumn
            notesRuns.append(contentsOf: DialogRowScanner.runs(of: rows[index], from: from).filter { !DialogRowScanner.isBlank($0) })
            notesRows.append(isFirst ? String(text.dropFirst(label.count)) : text)
        }
        guard !notesRows.isEmpty else { return unreadable() }
        let notes = notesRows.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        var openNotes: String?
        var savedNotes: String?
        if !notesRuns.isEmpty, notesRuns.allSatisfy(\.style.isItalic) {
            // The field is closed: its hint, or the notes it keeps.
            if DialogRowScanner.comparable(notes) != DialogRowScanner.comparable("press n to add notes") {
                savedNotes = notes
            }
        } else if !notesRuns.isEmpty, notesRuns.allSatisfy(\.style.isDim) {
            // Open and blank, showing its placeholder.
            openNotes = ""
        } else {
            openNotes = notes
        }

        // `Chat about this` under the rule, with the pointer when focused.
        // The option the focus left keeps its own pointer.
        var chat: OptionDraft?
        var end = innerRule + 1
        if end < rows.count, !rows[end].isBlank {
            let row = rows[end]
            let text = row.trimmedText
            let isPointed = text.hasPrefix("❯")
            let chatLabel = isPointed ? text.dropFirst().trimmingCharacters(in: .whitespaces) : text
            guard !chatLabel.isEmpty, DialogRowScanner.numberedOption(in: row, pointer: "❯") == nil else {
                return unreadable()
            }
            chat = OptionDraft(
                number: nil, rowIndex: end, labelColumn: row.indent ?? 0, isFocused: isPointed, label: chatLabel,
                labelIsInactive: false, isChat: true, lastRow: row)
            end += 1
        }
        guard let footerRows = footerRows(from: end), !footerRows.isEmpty else { return unreadable() }
        let footer = ClaudeFooter(rows: footerRows)
        let scan = OptionScan(drafts: drafts + (chat.map { [$0] } ?? []), end: end, footer: footer)
        if let rebinding = footer.rebinding {
            return unrecognized(
                from: top,
                String(localized: "The footer shows \u{201C}\(rebinding)\u{201D}; Kevin only sends Claude's default keys."),
                scan: scan, offersDigits: false)
        }
        guard footer.opensNotes else { return unreadable(scan) }

        var options: [DialogOption] = []
        for draft in drafts {
            options.append(
                DialogOption(
                    ordinal: options.count + 1, number: draft.number, label: draft.label, role: .answer,
                    isFocused: draft.isFocused && chat?.isFocused != true, isChecked: draft.isChecked))
        }
        if let chat {
            options.append(
                DialogOption(
                    ordinal: options.count + 1, number: nil, label: chat.label, role: .chat, isFocused: chat.isFocused))
        }
        guard options.filter(\.isFocused).count <= 1 else { return unreadable(scan) }

        var subject = DialogSubject()
        subject.questionHeaders = tabs.headers
        subject.question = title
        subject.showsPreviews = true
        subject.previewLines = lines
        subject.previewCutNote = cutNote
        let result = dialog(
            kind: .claudeQuestion, title: title, sourceSuffix: nil, positionLabel: nil, body: [], progress: tabs.active,
            options: options, top: top, scan: scan, subject: subject, notesText: openNotes, savedNotes: savedNotes)
        guard case .dialog(var parsed) = result else { return result }
        if let note = (bottom + 1..<innerRule).first(where: { rightText(of: rows[$0], from: boxColumn).hasPrefix(label) }) {
            parsed.terminalChoices.append(TerminalDialogSpan(choice: .notes, row: note, columns: boxColumn..<rows[note].contentWidth))
        }
        return .dialog(parsed)
    }

    /// The part of `row` left of `column`, without the blanks that pad it.
    private func clipped(_ row: ScreenRow, before column: Int) -> ScreenRow {
        var runs: [ScreenRun] = []
        for run in row.runs where run.column < column {
            var text = ""
            var position = run.column
            for character in run.text {
                let width = TerminalCellWidth.width(of: character)
                guard position + width <= column else { break }
                text.append(character)
                position += width
            }
            if !text.isEmpty {
                runs.append(ScreenRun(text: text, style: run.style, column: run.column, width: position - run.column))
            }
        }
        while let last = runs.popLast() {
            var text = Substring(last.text)
            while let character = text.last, ScreenRow.isBlank(character) { text = text.dropLast() }
            guard !text.isEmpty else { continue }
            runs.append(
                ScreenRun(text: String(text), style: last.style, column: last.column, width: TerminalCellWidth.width(of: text)))
            break
        }
        return ScreenRow(index: row.index, runs: runs)
    }

    /// The text of `row` from `column` on, without the blanks around it.
    private func rightText(of row: ScreenRow, from column: Int) -> String {
        ScreenRow.normalizedSpaces(row.text(from: column)).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Options

    private struct OptionScan {
        var drafts: [OptionDraft]
        /// The first row after the options.
        var end: Int
        var footer: ClaudeFooter?
        var problem: String?

        /// The last row the dialog covers.
        var lastRow: Int { footer?.rows.last?.index ?? end - 1 }
    }

    /// Reads the options from the first numbered row down, then the footer.
    /// Nil when rows after the options do not look like a footer, which
    /// means the block is not a live dialog.
    private func scanOptions(from first: Int, isQuestionPage: Bool, clippedAt: Int? = nil) -> OptionScan? {
        var drafts: [OptionDraft] = []
        var numbered = block.rows[...]
        var sawInnerRule = false
        var row = first
        while row < rows.count, row != clippedAt {
            let current = rows[row]
            if let next = numbered.first, next.rowIndex == row {
                drafts.append(readNumbered(next, isQuestionPage: isQuestionPage, isChat: false))
                numbered = numbered.dropFirst()
            } else if current.isBlank {
                break
            } else if isQuestionPage, !sawInnerRule, let button = buttonRow(current) {
                drafts.append(button)
            } else if isQuestionPage, DialogRowScanner.isRule(current, of: "─", minimumWidth: fullWidth) {
                sawInnerRule = true
            } else if isQuestionPage, sawInnerRule,
                let chat = DialogRowScanner.numberedOption(in: current, pointer: "❯"),
                chat.number == (drafts.last { $0.number != nil }?.number ?? 0) + 1
            {
                drafts.append(readNumbered(chat, isQuestionPage: true, isChat: true))
            } else if var last = drafts.popLast(), !last.isButton, let indent = current.indent,
                indent >= last.labelColumn
            {
                last.continuationRows.append(current.index)
                continueOption(&last, with: current)
                drafts.append(last)
            } else {
                break
            }
            row += 1
        }
        var scan = OptionScan(drafts: drafts, end: row)
        if !numbered.isEmpty {
            scan.problem = String(localized: "Option \(numbered.first?.number ?? 0) is not where the list continues.")
        }

        if let clippedAt, row != clippedAt { return nil }
        guard let footerRows = footerRows(from: clippedAt.map { $0 + 1 } ?? row) else { return nil }
        if clippedAt != nil {
            let hints = footerRows.map(\.trimmedText).joined(separator: " ")
            guard sawInnerRule, let chat = drafts.last, chat.isChat, chat.label == "Chat about this",
                  let other = drafts.dropLast().last, other.labelIsInactive, other.label == "Type something.",
                  hints == "Enter to select · ↑/↓ to navigate · Esc to cancel" else { return nil }
        }
        if !footerRows.isEmpty {
            let footer = ClaudeFooter(rows: footerRows)
            scan.footer = footer
            if scan.problem == nil, let rebinding = footer.rebinding {
                scan.problem = String(
                    localized: "The footer shows \u{201C}\(rebinding)\u{201D}; Kevin only sends Claude's default keys.")
            }
        }
        if scan.problem == nil, let stray = drafts.firstIndex(where: \.hasStrayRow) {
            scan.problem = String(localized: "Option \(stray + 1) has a row Kevin could not place.")
        }
        return scan
    }

    /// The footer's rows from `row` down, none when the dialog has no
    /// footer. Nil when the rows there do not look like one, which means
    /// the block is not a live dialog.
    private func footerRows(from row: Int) -> [ScreenRow]? {
        var footerRows: [ScreenRow] = []
        var index = row
        var sawSessionRule = false
        // Claude Code 2.1.301 draws a rule under the dialog that carries the
        // session's name (`──── create-q-txt-probe ─`): right under the
        // footer, or under blank rows when a later question page keeps the
        // first page's height. The input box's own top rule looks the same,
        // but its prompt row follows, so the rows below aren't blank.
        func skipSessionRule() {
            guard !sawSessionRule, index < rows.count,
                DialogRowScanner.isLabeledRule(rows[index], of: "─", minimumWidth: fullWidth)
            else { return }
            sawSessionRule = true
            index += 1
        }
        while index < rows.count, rows[index].isBlank { index += 1 }
        while index < rows.count, !rows[index].isBlank {
            skipSessionRule()
            if sawSessionRule { break }
            guard isInactiveRow(rows[index]) else { return nil }
            footerRows.append(rows[index])
            index += 1
        }
        while index < rows.count, rows[index].isBlank { index += 1 }
        skipSessionRule()
        guard rows[index...].allSatisfy(\.isBlank) else { return nil }
        return footerRows
    }

    /// - Parameter shown: The option's row cut at a box beside the options.
    private func readNumbered(
        _ numbered: NumberedOptionRow, in shown: ScreenRow? = nil, isQuestionPage: Bool, isChat: Bool
    ) -> OptionDraft {
        let row = shown ?? rows[numbered.rowIndex]
        var runs = DialogRowScanner.runs(of: row, from: numbered.labelColumn)
        var isChecked: Bool?
        if isQuestionPage, let box = Self.checkbox(in: runs.map(\.text).joined()) {
            isChecked = box.isChecked
            runs = DialogRowScanner.runs(of: row, from: numbered.labelColumn + box.width)
        }
        let reading = readRuns(runs)
        var draft = OptionDraft(
            number: numbered.number, rowIndex: numbered.rowIndex, labelColumn: numbered.labelColumn,
            isFocused: numbered.isPointed, isChecked: isChecked, label: reading.label,
            labelIsInactive: reading.labelIsInactive, detail: reading.detail, field: reading.field,
            isFeedback: reading.feedbackLabel != nil, droppedResidue: reading.droppedResidue, isChat: isChat,
            lastRow: row)
        if let feedbackLabel = reading.feedbackLabel { draft.label = feedbackLabel }
        if reading.isMarkedChosen { draft.isChecked = true }
        return draft
    }

    /// An unnumbered button under a multi-select question (`Next`,
    /// `Submit`): bold text, with the pointer at column 0 when focused.
    private func buttonRow(_ row: ScreenRow) -> OptionDraft? {
        guard DialogRowScanner.numberedOption(in: row, pointer: "❯") == nil else { return nil }
        let pointed = row.text.first == "❯"
        let runs = row.runs.filter { !DialogRowScanner.isBlank($0) && !(pointed && $0.column == 0) }
        let label = runs.map(\.text).joined().trimmingCharacters(in: .whitespaces)
        guard !runs.isEmpty, runs.allSatisfy(\.style.isBold), !label.isEmpty, !label.contains(" ") else { return nil }
        return OptionDraft(
            number: nil, rowIndex: row.index, labelColumn: runs.first?.column ?? 0, isFocused: pointed,
            label: label, labelIsInactive: false, isButton: true, lastRow: row)
    }

    /// Adds a row below an option's first row: a wrapped label or field, an
    /// inline description's continuation, or a description on its own row.
    private func continueOption(_ draft: inout OptionDraft, with row: ScreenRow) {
        let runs = DialogRowScanner.runs(of: row, from: draft.labelColumn)
        let text = runs.map(\.text).joined()
        let visible = runs.filter { !DialogRowScanner.isBlank($0) }
        let allInactive = !visible.isEmpty && visible.allSatisfy { $0.style.foreground == block.inactive }
        if allInactive {
            let wrapsPlaceholder =
                draft.field == nil && draft.detail == nil && draft.labelIsInactive
                && !DialogRowScanner.wouldFit(firstWordOf: text, after: draft.lastRow, columns: columns)
            if wrapsPlaceholder {
                draft.label = join(draft.label, text, after: draft.lastRow, boxColumn: draft.labelColumn)
                draft.lastRow = row
            } else {
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                draft.detail = draft.detail.map { $0.isEmpty ? trimmed : $0 + " " + trimmed } ?? trimmed
            }
            return
        }
        if draft.detail != nil {
            draft.hasStrayRow = true
            return
        }
        if let field = draft.field {
            switch field {
            case .typed(let typed):
                let more = FieldText.read(runs)
                let addition =
                    switch more {
                    case .typed(let text), .placeholder(let text): text
                    }
                draft.field = .typed(join(typed, addition, after: draft.lastRow, boxColumn: draft.labelColumn))
            case .placeholder(let placeholder):
                draft.field = .placeholder(join(placeholder, text, after: draft.lastRow, boxColumn: draft.labelColumn))
            }
            draft.lastRow = row
            return
        }
        let reading = readRuns(runs)
        draft.label = join(draft.label, reading.label, after: draft.lastRow, boxColumn: draft.labelColumn)
        draft.lastRow = row
        if reading.droppedResidue { draft.droppedResidue = true }
        if let detail = reading.detail { draft.detail = detail.trimmingCharacters(in: .whitespaces) }
    }

    /// Splits an option row's runs into label, inline description and
    /// field. The label is the default- or accent-colored text after the
    /// number; an inactive run is a description only after ` · `. Any other
    /// inactive run after the label is residue a narrow redraw left behind
    /// (`No` followed by a stale `r you`) and is dropped with the rest of
    /// the row.
    private func readRuns(_ runs: [ScreenRun]) -> OptionRowReading {
        var reading = OptionRowReading()
        if runs.contains(where: \.style.isReverse) {
            return readField(runs)
        }
        if let note = noteWithoutCursor(runs) { return note }
        var detail: String?
        for run in runs {
            if detail != nil {
                detail?.append(run.text)
                continue
            }
            if DialogRowScanner.isBlank(run) {
                reading.label += run.text
                continue
            }
            if run.style.foreground == block.inactive {
                let text = run.text.drop(while: ScreenRow.isBlank)
                if text.hasPrefix("·") {
                    detail = String(text.dropFirst())
                    continue
                }
                if reading.labelIsInactive || reading.label.allSatisfy(ScreenRow.isBlank) {
                    reading.labelIsInactive = true
                    reading.label += run.text
                    continue
                }
                reading.droppedResidue = true
                break
            }
            if reading.labelIsInactive {
                reading.droppedResidue = true
                break
            }
            reading.label += run.text
        }
        var label = ScreenRow.normalizedSpaces(reading.label).trimmingCharacters(in: .whitespaces)
        if label.hasSuffix(" ✔") {
            label = String(label.dropLast(2))
            reading.isMarkedChosen = true
        }
        reading.label = label
        reading.detail = detail.map { ScreenRow.normalizedSpaces($0).trimmingCharacters(in: .whitespaces) }
        return reading
    }

    /// A row with the cursor in it: a text field, or a `Yes`/`No` row Tab
    /// turned into a note field (`No, ` in the accent color, then the
    /// field).
    private func readField(_ runs: [ScreenRun]) -> OptionRowReading {
        var reading = OptionRowReading()
        let visible = runs.enumerated().filter { !DialogRowScanner.isBlank($0.element) && !$0.element.style.isReverse }
        if let accent = block.accent, let first = visible.first, first.element.style.foreground == accent,
            first.offset < (runs.firstIndex(where: \.style.isReverse) ?? 0)
        {
            let label = first.element.text.trimmingCharacters(in: .whitespaces)
            if label.hasSuffix(",") {
                reading.feedbackLabel = String(label.dropLast())
                reading.label = String(label.dropLast())
                reading.field = FieldText.read(Array(runs[(first.offset + 1)...]))
                return reading
            }
        }
        let field = FieldText.read(runs)
        reading.field = field
        if case .placeholder(let text) = field { reading.label = text }
        return reading
    }

    /// The first row of a note too long for its row, which leaves the
    /// cursor cell out: `No, ` in the accent color, then the note's start,
    /// wrapped onto the next rows or cut off with `…`. Dim text alone is the
    /// empty note's placeholder, as in a field with its cursor.
    private func noteWithoutCursor(_ runs: [ScreenRun]) -> OptionRowReading? {
        let visible = runs.enumerated().filter { !DialogRowScanner.isBlank($0.element) }
        guard let accent = block.accent, let first = visible.first, first.element.style.foreground == accent,
            visible.count > 1
        else { return nil }
        let label = first.element.text.trimmingCharacters(in: .whitespaces)
        let rest = runs[(first.offset + 1)...]
        guard label.hasSuffix(","),
            rest.allSatisfy({
                DialogRowScanner.isBlank($0) || ($0.style.foreground != accent && $0.style.foreground != block.inactive)
            })
        else { return nil }
        var reading = OptionRowReading()
        reading.feedbackLabel = String(label.dropLast())
        reading.label = String(label.dropLast())
        reading.field = FieldText.read(Array(rest))
        return reading
    }

    /// `[ ] `, `[✔] ` and the like at the start of a multi-select option.
    private static func checkbox(in text: String) -> (isChecked: Bool, width: Int)? {
        let characters = Array(text.prefix(4))
        guard characters.count == 4, characters[0] == "[", characters[2] == "]", ScreenRow.isBlank(characters[3])
        else { return nil }
        switch characters[1] {
        case " ": return (false, 4)
        case "✔", "✓", "x", "X", "×": return (true, 4)
        default: return nil
        }
    }

    // MARK: Regions

    /// The nearest full-width `─` rule above `row`: the dialog's top, or
    /// the plan's lower box.
    private func topRule(above row: Int) -> Int? {
        (0..<row).reversed().first { index in
            DialogRowScanner.isRule(rows[index], of: "─", minimumWidth: fullWidth) && (rows[index].indent ?? 0) <= 2
        }
    }

    /// The rows between a permission dialog's title and its options, split
    /// by the `╌` rules around the command, diff or URL. Tips are dropped.
    private func bodySections(from start: Int, to end: Int) -> (before: [String], content: [ScreenRow], after: [String]) {
        var index = start
        if index < end, isBoldRow(rows[index]), rows[index].trimmedText.hasPrefix("Tip:") {
            index += 1
            while index < end, isBoldRow(rows[index]) { index += 1 }
        }
        let dashed = (index..<end).filter { DialogRowScanner.isRule(rows[$0], of: "╌", minimumWidth: fullWidth) }
        guard let open = dashed.first else {
            return (paragraphs(in: index..<end, unquoting: true), [], [])
        }
        let close = dashed.dropFirst().first ?? end
        let content = (open + 1..<close).map { withoutQuoteBar(rows[$0]) }
        let after = close < end ? paragraphs(in: close + 1..<end, unquoting: true) : []
        return (paragraphs(in: index..<open, unquoting: true), content, after)
    }

    /// The plan's upper box: its title and plan rows, as far as the screen
    /// shows them. A long plan pushes the title off the top.
    private func planUpperBox(above lowerRule: Int) -> (title: String?, planRows: [String], top: Int?) {
        var index = lowerRule - 1
        while index >= 0, rows[index].isBlank { index -= 1 }
        guard index >= 0, DialogRowScanner.isRule(rows[index], of: "╌", minimumWidth: fullWidth) else {
            return (nil, [], nil)
        }
        let close = index
        index -= 1
        while index >= 0, !DialogRowScanner.isRule(rows[index], of: "╌", minimumWidth: fullWidth) { index -= 1 }
        let planRows = (max(index + 1, 0)..<close).map { rows[$0].trimmedText }.filter { !$0.isEmpty }
        guard index >= 0 else { return (nil, planRows, nil) }
        let titleIndex = (max(0, index - 6)..<index).reversed().first { isBoldRow(rows[$0]) }
        let top = titleIndex.flatMap { title in (max(0, title - 3)..<title).reversed().first { isRuleRow(rows[$0]) } }
        return (titleIndex.map { rows[$0].trimmedText }, planRows, top ?? titleIndex)
    }

    /// ` ● <question>` and `   → <answer>` pairs. A row indented past the
    /// marker continues the text above it: a long answer wraps.
    private func reviewAnswers(in range: Range<Int>) -> [DialogSubject.ReviewAnswer] {
        var answers: [DialogSubject.ReviewAnswer] = []
        // The text a further row may continue, with its marker's indent.
        var open: (isAnswer: Bool, indent: Int)?
        for index in range {
            let unquoted = withoutQuoteBar(rows[index])
            let text = unquoted.trimmedText
            let indent = unquoted.indent ?? 0
            if text.hasPrefix("●") || text.hasPrefix("•") {
                answers.append(.init(question: text.dropFirst().trimmingCharacters(in: .whitespaces), answer: ""))
                open = (false, indent)
            } else if text.hasPrefix("→"), let last = answers.indices.last {
                answers[last].answer = text.dropFirst().trimmingCharacters(in: .whitespaces)
                open = (true, indent)
            } else if let field = open, !text.isEmpty, indent > field.indent, let last = answers.indices.last {
                if field.isAnswer {
                    answers[last].answer += " " + text
                } else {
                    answers[last].question += " " + text
                }
            } else {
                open = nil
            }
        }
        return answers
    }

    /// `url:` and `prompt:` entries, wrapped rows joined to their entry.
    private func labeledEntries(_ content: [ScreenRow], labels: [String]) -> [String] {
        var entries: [(text: String, row: ScreenRow)] = []
        for row in content where !row.isBlank {
            let text = row.trimmedText
            let lowered = text.lowercased()
            if labels.contains(where: lowered.hasPrefix) || entries.isEmpty {
                entries.append((text, row))
            } else if let last = entries.indices.last {
                entries[last].text = join(entries[last].text, text, after: entries[last].row, boxColumn: row.indent ?? 0)
                entries[last].row = row
            }
        }
        return entries.map(\.text)
    }

    /// Consecutive non-blank rows joined as wrapped text; blank rows, rules,
    /// quote-bar boundaries and the unattended auto-block banner separate
    /// paragraphs.
    private func paragraphs(in range: Range<Int>, unquoting: Bool = false) -> [String] {
        var result: [String] = []
        var current: [ScreenRow] = []
        var currentQuoted: Bool?
        func flush() {
            guard !current.isEmpty else { return }
            let joined = joinRows(current)
            result.append(unquoting ? ClaudeAutoBlockCountdown.normalized(joined) : joined)
            current = []
            currentQuoted = nil
        }
        for index in range {
            let raw = rows[index]
            if raw.isBlank || isRuleRow(raw) {
                flush()
                continue
            }
            let row = unquoting ? withoutQuoteBar(raw) : raw
            let wasQuoted = unquoting && row.text != raw.text
            if row.isBlank {
                flush()
                continue
            }
            if let currentQuoted, currentQuoted != wasQuoted {
                flush()
            } else if unquoting, ClaudeAutoBlockCountdown.startsBanner(row.trimmedText) {
                flush()
            }
            current.append(row)
            currentQuoted = wasQuoted
        }
        flush()
        return result
    }

    /// Drops the dim `│ ` border Claude draws to the left of a wrapped
    /// description, command, URL, prompt or permission reason, keeping each
    /// run's column so wrapped-word checks still see where the box starts
    /// and where the row ended.
    private func withoutQuoteBar(_ row: ScreenRow) -> ScreenRow {
        guard let indent = row.indent, indent <= 2 else { return row }
        let rest = row.text(from: indent)
        guard rest.first == "│" else { return row }
        let after = rest.dropFirst()
        guard after.isEmpty || after.first.map(ScreenRow.isBlank) == true,
            let runIndex = row.runs.firstIndex(where: { $0.column <= indent && indent < $0.endColumn })
        else { return row }
        let run = row.runs[runIndex]
        guard run.style.isDim || run.style.foreground != nil else { return row }
        var updated = ""
        var column = run.column
        for character in run.text {
            updated.append(column == indent ? " " : character)
            column += TerminalCellWidth.width(of: character)
        }
        var runs = row.runs
        runs[runIndex] = ScreenRun(text: updated, style: run.style, column: run.column, width: run.width)
        return ScreenRow(index: row.index, runs: runs)
    }

    private func joinRows(_ group: [ScreenRow]) -> String {
        var text = ""
        var previous: ScreenRow?
        for row in group where !row.isBlank {
            if let previous {
                text = join(text, row.trimmedText, after: previous, boxColumn: row.indent ?? 0)
            } else {
                text = row.trimmedText
            }
            previous = row
        }
        return text
    }

    private func join(_ head: String, _ tail: String, after row: ScreenRow, boxColumn: Int) -> String {
        DialogRowScanner.join(
            ScreenRow.normalizedSpaces(head), ScreenRow.normalizedSpaces(tail), wrap: .claude, previousRow: row,
            columns: columns, boxColumn: boxColumn)
    }

    private func isInactiveRow(_ row: ScreenRow) -> Bool {
        let visible = row.visibleRuns
        return !visible.isEmpty && visible.allSatisfy { $0.style.foreground == block.inactive }
    }

    private func isBoldRow(_ row: ScreenRow) -> Bool {
        let visible = row.visibleRuns
        return !visible.isEmpty && visible.allSatisfy(\.style.isBold)
    }

    private func isRuleRow(_ row: ScreenRow) -> Bool {
        ["─", "╌", "▔"].contains { DialogRowScanner.isRule(row, of: $0, minimumWidth: fullWidth) }
    }

    /// A title row: the bold text at its start, then an optional
    /// ` · from …` source and a right-aligned `1 of N`.
    private static func title(of row: ScreenRow) -> (text: String, suffix: String?, position: String?) {
        var title = ""
        var rest = ""
        var inTitle = true
        for run in row.runs {
            if inTitle, run.style.isBold || DialogRowScanner.isBlank(run) && title.allSatisfy(ScreenRow.isBlank) {
                title += run.text
                continue
            }
            inTitle = false
            rest += run.text
        }
        var remainder = ScreenRow.normalizedSpaces(rest).trimmingCharacters(in: .whitespaces)
        var position: String?
        if let range = remainder.range(of: #"\d+ of \d+$"#, options: .regularExpression) {
            position = String(remainder[range])
            remainder = remainder[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        }
        if remainder.hasPrefix("·") {
            remainder = remainder.dropFirst().trimmingCharacters(in: .whitespaces)
        }
        return (title.trimmingCharacters(in: .whitespaces), remainder.isEmpty ? nil : remainder, position)
    }

    // MARK: Results

    private func dialog(
        kind: BlockedDialogKind, title: String, sourceSuffix: String?, positionLabel: String?, body: [String],
        progress: String?, options: [DialogOption], top: Int, scan: OptionScan, subject: DialogSubject,
        notesText: String? = nil, savedNotes: String? = nil
    ) -> DialogParseResult {
        let focus = DialogFocusState(
            focusedOrdinal: options.first(where: \.isFocused)?.ordinal,
            checked: Set(options.filter { $0.isChecked == true }.map(\.ordinal)),
            inputText: options.first(where: \.isFocused).flatMap { option in
                if case .text(let text) = option.input { return text }
                return nil
            },
            notesText: notesText, savedNotes: savedNotes,
            feedbackOrdinal: zip(options, scan.drafts).first { $0.1.isFeedback }?.0.ordinal)
        let previewEdge = subject.showsPreviews ? scan.drafts.first.flatMap { previewBoxColumn(in: rows[$0.rowIndex]) } : nil
        let spans = scan.drafts.enumerated().flatMap { index, draft in
            ([draft.rowIndex] + draft.continuationRows).map { row in
                let edge = draft.isChat ? nil : previewEdge
                return TerminalDialogSpan(choice: .option(index + 1), row: row,
                                          columns: edge.map { 0..<min($0, rows[row].contentWidth) })
            }
        }
        let fingerprint = DialogFingerprint(
            program: .claude, kind: kind, title: title, sourceSuffix: sourceSuffix,
            body: subject.clippedQuestionIndicator.map { body + [$0] } ?? body, progress: progress, options: options)
        return .dialog(
            BlockedDialog(
                kind: kind, title: title, sourceSuffix: sourceSuffix, positionLabel: positionLabel, body: body,
                progress: progress, options: options, rows: top..<(scan.lastRow + 1), fingerprint: fingerprint,
                focus: focus, subject: subject, terminalChoices: spans))
    }

    /// The generic card for the rows from `top`. Without `offersDigits` it
    /// offers no option buttons, only the key pad: beside a preview a digit
    /// only moves the focus, so a button would never answer.
    private func unrecognized(
        from top: Int?, _ reason: String, scan: OptionScan? = nil, offersDigits: Bool = true
    ) -> DialogParseResult {
        let firstOption = block.rows.first?.rowIndex ?? 0
        let start = top ?? max(0, firstOption - 12)
        let lastOptionRow = block.rows.last?.rowIndex ?? firstOption
        let end = scan.map { max($0.lastRow, lastOptionRow) } ?? lastFooterRow(after: lastOptionRow)
        var numbered: [Int: String] = [:]
        for index in start...end where offersDigits {
            // Option numbers carry a color; numbers in a plan or command
            // do not.
            guard let option = DialogRowScanner.numberedOption(in: rows[index], pointer: "❯"),
                option.numberStyle.foreground != nil
            else { continue }
            let label = readRuns(DialogRowScanner.runs(of: rows[index], from: option.labelColumn)).label
            numbered[option.number] = label
        }
        let footerRows = Set(scan?.footer?.rows.map(\.index) ?? [])
        return .unrecognized(
            ClaudeExcerpt.make(rows: Array(rows[start...end]), footerRows: footerRows, numbered: numbered, reason: reason))
    }

    /// The last non-blank row of the trailing block after `row`.
    private func lastFooterRow(after row: Int) -> Int {
        var last = row
        for index in (row + 1)..<rows.count where !rows[index].isBlank { last = index }
        return last
    }
}

/// Claude Code's unattended permission timer (`⚠ Claude Code will
/// automatically block this request in 1:16, to avoid holding up an
/// unattended session`, or `in about 2 minutes` in screen-reader mode).
/// It ticks every second while the same dialog waits, so its remaining
/// time stays out of the body and fingerprint.
private enum ClaudeAutoBlockCountdown {
    static func startsBanner(_ trimmedText: String) -> Bool {
        var rest = Substring(trimmedText)
        if let first = rest.first, first == "⚠" || first == "!" {
            rest = rest.dropFirst()
            if rest.first == "\u{FE0F}" { rest = rest.dropFirst() }
            rest = rest.drop(while: \.isWhitespace)
        }
        return rest.hasPrefix("Claude Code will automatically")
            || (trimmedText.first == "⚠" && rest.hasPrefix("Claude Code"))
    }

    static func normalized(_ text: String) -> String {
        text.replacing(
            /Claude Code will automatically block this request in (?:\d+:\d{2}|about \d+ (?:minute|second)s?)/,
            with: "Claude Code will automatically block this request")
    }
}

/// Builds generic-card excerpts for Claude screens.
enum ClaudeExcerpt {
    static func make(rows: [ScreenRow], footerRows: Set<Int>, numbered: [Int: String], reason: String)
        -> GenericDialogExcerpt
    {
        let trimmed = Array(rows.drop(while: \.isBlank).reversed().drop(while: \.isBlank).reversed())
        let fingerprintRows = Self.fingerprintRows(from: trimmed, footerRows: footerRows)
        return GenericDialogExcerpt(
            rows: trimmed, numbered: numbered, reason: reason,
            fingerprint: DialogFingerprint(program: .claude, excerptRows: fingerprintRows))
    }

    private static func fingerprintRows(from rows: [ScreenRow], footerRows: Set<Int>) -> [String] {
        let kept = rows.filter { !footerRows.contains($0.index) }
        var result: [String] = []
        var index = 0
        while index < kept.count {
            let row = kept[index]
            if ClaudeAutoBlockCountdown.startsBanner(row.trimmedText) {
                var banner = row.trimmedText
                index += 1
                while index < kept.count, !banner.contains("unattended session") {
                    let next = kept[index]
                    let text = next.trimmedText
                    if next.isBlank || Self.stopsBanner(next, trimmedText: text) { break }
                    banner += " " + text
                    index += 1
                }
                result.append(ClaudeAutoBlockCountdown.normalized(banner))
                continue
            }
            result.append(row.text)
            index += 1
        }
        return result
    }

    private static func stopsBanner(_ row: ScreenRow, trimmedText: String) -> Bool {
        if DialogRowScanner.numberedOption(in: row, pointer: "❯") != nil { return true }
        if trimmedText.hasPrefix("❯ ") || trimmedText.hasPrefix("Do you want to ") { return true }
        return ["─", "╌", "▔"].contains { DialogRowScanner.isRule(row, of: $0, minimumWidth: 8) }
    }
}

/// Claude's folder-trust dialog at startup: a warning-colored rule, the
/// bold `Accessing workspace:` title and two unnumbered options. Esc and
/// `No, exit` quit Claude Code.
private enum ClaudeTrustDialogReader {
    static let title = "Accessing workspace:"

    static func read(_ screen: ANSIScreen) -> DialogParseResult? {
        let rows = screen.rows
        let fullWidth = max(8, screen.columns - 4)
        guard
            let titleIndex = rows.lastIndex(where: { row in
                row.trimmedText == title && row.visibleRuns.allSatisfy(\.style.isBold)
            }), titleIndex > 0, DialogRowScanner.isRule(rows[titleIndex - 1], of: "─", minimumWidth: fullWidth),
            let last = rows.lastIndex(where: { !$0.isBlank }), last > titleIndex
        else { return nil }
        let top = titleIndex - 1

        // The footer, then a blank row, then the options above it.
        var footerStart = last
        while footerStart > titleIndex, !rows[footerStart - 1].isBlank { footerStart -= 1 }
        var optionsEnd = footerStart - 1
        while optionsEnd > titleIndex, rows[optionsEnd].isBlank { optionsEnd -= 1 }
        var optionsStart = optionsEnd
        while optionsStart > titleIndex + 1, !rows[optionsStart - 1].isBlank { optionsStart -= 1 }
        let footer = ClaudeFooter(rows: Array(rows[footerStart...last]))
        let optionRows = optionsStart <= optionsEnd ? Array(rows[optionsStart...optionsEnd]) : []

        // The options carry no numbers, so the generic card offers no
        // option buttons, only its key pad.
        func unrecognized(_ reason: String) -> DialogParseResult {
            .unrecognized(
                ClaudeExcerpt.make(
                    rows: Array(rows[top...last]), footerRows: Set(footerStart...last), numbered: [:],
                    reason: reason))
        }

        guard footerStart > optionsEnd + 1, optionRows.count == 2 else {
            return unrecognized(String(localized: "The trust dialog's options are not where Kevin expects them."))
        }
        if let rebinding = footer.rebinding {
            return unrecognized(String(localized: "The footer shows \u{201C}\(rebinding)\u{201D}; Kevin only sends Claude's default keys."))
        }
        var options: [DialogOption] = []
        for (index, row) in optionRows.enumerated() {
            let text = row.trimmedText
            let isFocused = text.hasPrefix("❯")
            let label = isFocused ? text.dropFirst().trimmingCharacters(in: .whitespaces) : text
            let role: DialogOptionRole? =
                if label.hasPrefix("No") {
                    .exitProgram
                } else if label.hasPrefix("Yes") {
                    .trust
                } else {
                    nil
                }
            guard let role else {
                return unrecognized(String(localized: "The trust dialog offers \u{201C}\(label)\u{201D}, which Kevin does not know."))
            }
            options.append(DialogOption(ordinal: index + 1, number: nil, label: label, role: role, isFocused: isFocused))
        }
        guard Set(options.map(\.role)) == [.exitProgram, .trust] else {
            return unrecognized(String(localized: "The trust dialog's options are not a Yes and a No."))
        }

        var body: [String] = []
        var subject = DialogSubject()
        var paragraph: [ScreenRow] = []
        func flush() {
            guard !paragraph.isEmpty else { return }
            var text = ""
            var previous: ScreenRow?
            for row in paragraph {
                text =
                    previous.map {
                        DialogRowScanner.join(
                            text, row.trimmedText, wrap: .claude, previousRow: $0, columns: screen.columns,
                            boxColumn: row.indent ?? 0)
                    } ?? row.trimmedText
                previous = row
            }
            body.append(text)
            paragraph = []
        }
        for index in (titleIndex + 1)..<optionsStart {
            let row = rows[index]
            if row.isBlank {
                flush()
                continue
            }
            // Leave out the inactive `Security guide` link.
            guard row.visibleRuns.contains(where: { $0.style.foreground == nil }) else { continue }
            if subject.workspacePath == nil, row.visibleRuns.allSatisfy(\.style.isBold) {
                subject.workspacePath = row.trimmedText
            }
            paragraph.append(row)
        }
        flush()

        let focus = DialogFocusState(focusedOrdinal: options.first(where: \.isFocused)?.ordinal)
        let fingerprint = DialogFingerprint(
            program: .claude, kind: .claudeWorkspaceTrust, title: title, sourceSuffix: nil, body: body, progress: nil,
            options: options)
        return .dialog(
            BlockedDialog(
                kind: .claudeWorkspaceTrust, title: title, sourceSuffix: nil, positionLabel: nil, body: body,
                progress: nil, options: options, rows: top..<(last + 1), fingerprint: fingerprint, focus: focus,
                subject: subject, terminalChoices: TerminalDialogSpan.options(optionRows.map { [$0.index] })))
    }
}

/// A Claude dialog without numbered options that is not the trust dialog,
/// such as a tool prompt that defaults to No. Heeler cannot name its
/// options, so it goes to the generic card when its footer and a pointer
/// row show it is a live dialog.
private enum ClaudeLooseDialogReader {
    static func read(_ screen: ANSIScreen) -> DialogParseResult {
        let rows = screen.rows
        guard let last = rows.lastIndex(where: { !$0.isBlank }) else { return .none }
        let footer = rows[last]
        let text = footer.trimmedText
        // Footers are drawn in one color, never the default.
        let footerColors = Set(footer.visibleRuns.map(\.style.foreground))
        guard footerColors.count == 1, let footerColor = footerColors.first, footerColor != nil,
            ["to cancel", "to confirm", "to select"].contains(where: text.contains)
        else { return .none }
        let pointerRow = (max(0, last - 12)..<last).reversed().first { index in
            let row = rows[index]
            guard let indent = row.indent, indent <= 4 else { return false }
            let trimmed = row.trimmedText
            return trimmed.hasPrefix("❯ ") && row.run(at: indent)?.style.background == nil
        }
        guard let pointerRow else { return .none }
        let fullWidth = max(8, screen.columns - 4)
        let top =
            (max(0, pointerRow - 25)..<pointerRow).reversed().first {
                DialogRowScanner.isRule(rows[$0], of: "─", minimumWidth: fullWidth)
            } ?? max(0, pointerRow - 12)
        return .unrecognized(
            ClaudeExcerpt.make(
                rows: Array(rows[top...last]), footerRows: [last], numbered: [:],
                reason: String(localized: "The dialog's options are not numbered.")))
    }
}

/// A free-text / write-in option in an interactive terminal prompt (such as Claude's
/// `Type something.`, Agy's `Write-in...`, or `Other` / `Custom...` / `Write your own`).
struct TerminalWriteInTarget: Equatable, Sendable {
    let optionNumber: Int?
    let ordinal: Int?
    let label: String
    let program: ChatProgram
    let isFocusedOnScreen: Bool
    let hasActiveCursor: Bool
    var isExplicitlySelected: Bool = false
    var focusKeys: [String] = []
    var dialogFingerprint: DialogFingerprint? = nil
    var isDialogOnScreen: Bool = true

    /// True when the Composer should allow sending free-text directly into this prompt.
    var allowsComposerWriteIn: Bool {
        isFocusedOnScreen || hasActiveCursor || isExplicitlySelected
    }
}

/// Snapshot of write-in targets detected on the current terminal screen.
struct TerminalWriteInState: Equatable, Sendable {
    static let empty = TerminalWriteInState(activeTarget: nil, availableTargets: [], hasBlockedDialog: false)

    let activeTarget: TerminalWriteInTarget?
    let availableTargets: [TerminalWriteInTarget]
    let hasBlockedDialog: Bool

    func target(for choice: TerminalDialogChoice) -> TerminalWriteInTarget? {
        switch choice {
        case .option(let ordinal):
            return availableTargets.first { $0.ordinal == ordinal }
                ?? availableTargets.first { $0.optionNumber == ordinal }
        case .notes:
            return activeTarget?.optionNumber == nil ? activeTarget : nil
        case .tab:
            return nil
        }
    }

    func target(forNumber number: Int) -> TerminalWriteInTarget? {
        availableTargets.first { $0.optionNumber == number || $0.ordinal == number }
    }
}

/// Detects active and available write-in / free-text options across parsed dialogs and
/// scrolled or generic terminal menus (including `↑ 2.` / `› 3. [T]ype something.`).
enum TerminalWriteInDetector {
    static func detect(screen: ANSIScreen, dialog: BlockedDialog?, program: ChatProgram) -> TerminalWriteInState {
        if let dialog {
            return detect(in: dialog, screen: screen)
        }
        return detectRawMenu(in: screen, program: program)
    }

    static func isWriteInLabel(_ raw: String) -> Bool {
        let trimmed = ScreenRow.normalizedSpaces(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let stripped = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".…:"))
        switch stripped {
        case "type something", "other", "custom", "write your own", "write-in", "write in",
             "tell claude what to change", "none of the above":
            return true
        default:
            return stripped.hasPrefix("type your own") || stripped.hasPrefix("enter custom")
        }
    }

    private static func detect(in dialog: BlockedDialog, screen: ANSIScreen) -> TerminalWriteInState {
        if let feedbackOrdinal = dialog.focus.feedbackOrdinal,
           let option = dialog.option(feedbackOrdinal) {
            let target = TerminalWriteInTarget(
                optionNumber: option.number,
                ordinal: option.ordinal,
                label: option.label,
                program: dialog.program,
                isFocusedOnScreen: true,
                hasActiveCursor: true,
                focusKeys: [],
                dialogFingerprint: dialog.fingerprint)
            return TerminalWriteInState(activeTarget: target, availableTargets: [target], hasBlockedDialog: true)
        }

        if dialog.focus.notesText != nil {
            let focusedOption = dialog.focus.focusedOrdinal.flatMap(dialog.option)
            let target = TerminalWriteInTarget(
                optionNumber: focusedOption?.number,
                ordinal: focusedOption?.ordinal,
                label: focusedOption?.label ?? String(localized: "Notes"),
                program: dialog.program,
                isFocusedOnScreen: true,
                hasActiveCursor: true,
                focusKeys: [],
                dialogFingerprint: dialog.fingerprint)
            return TerminalWriteInState(activeTarget: target, availableTargets: [target], hasBlockedDialog: true)
        }

        var targets: [TerminalWriteInTarget] = []
        for option in dialog.options {
            let isOther = option.role == .otherText || isWriteInLabel(option.label)
            let hasRowCursor = rowHasReverseCursor(option: option, in: dialog, screen: screen)
            guard isOther || (option.isFocused && hasRowCursor) else { continue }
            let isFocused = dialog.focus.focusedOrdinal == option.ordinal || option.isFocused
            let fieldActive: Bool = switch dialog.kind {
            case .agyQuestion:
                dialog.focus.feedbackOrdinal == option.ordinal
            case .codexQuestion:
                isFocused && dialog.focus.notesText != nil
            default:
                isFocused && (option.input != nil || hasRowCursor || isOther)
            }
            var focusKeys: [String] = []
            if !fieldActive {
                if let digit = DialogActionPlanner.digitKey(option.number) {
                    focusKeys = [digit]
                } else if let plan = try? TerminalDialogAnswer.plan(.option(option.ordinal), on: dialog) {
                    focusKeys = plan.steps.compactMap {
                        if case .keys(let keys) = $0 { return keys.first }
                        return nil
                    }
                }
            }
            targets.append(TerminalWriteInTarget(
                optionNumber: option.number,
                ordinal: option.ordinal,
                label: option.label,
                program: dialog.program,
                isFocusedOnScreen: fieldActive,
                hasActiveCursor: isFocused && (hasRowCursor || dialog.focus.inputText != nil),
                focusKeys: focusKeys,
                dialogFingerprint: dialog.fingerprint))
        }
        let active = targets.first(where: { $0.isFocusedOnScreen || $0.hasActiveCursor })
        return TerminalWriteInState(activeTarget: active, availableTargets: targets, hasBlockedDialog: true)
    }

    private static func rowHasReverseCursor(option: DialogOption, in dialog: BlockedDialog, screen: ANSIScreen) -> Bool {
        let rows = dialog.terminalChoices.filter { $0.choice == .option(option.ordinal) }.map(\.row)
        for rowIndex in rows where screen.rows.indices.contains(rowIndex) {
            if screen.rows[rowIndex].runs.contains(where: \.style.isReverse) { return true }
        }
        return false
    }

    private struct RawOption {
        let number: Int
        let rowIndex: Int
        let label: String
        let isFocused: Bool
        let hasScrollMarker: Bool
        let hasReverseCursor: Bool
    }

    private static func detectRawMenu(in screen: ANSIScreen, program: ChatProgram) -> TerminalWriteInState {
        let parsedExcerpt = BlockedDialogParser.parse(screen, program: program).excerpt
        let rawOptions = screen.rows.compactMap(parseRawNumberedRow)
        guard !rawOptions.isEmpty else {
            return TerminalWriteInState(
                activeTarget: nil, availableTargets: [], hasBlockedDialog: parsedExcerpt != nil)
        }
        let hasMenuStructure = parsedExcerpt != nil
            || hasDialogFooter(in: screen)
            || (rawOptions.count >= 2 && rawOptions.contains(where: { $0.isFocused || $0.hasScrollMarker || $0.hasReverseCursor }))
        guard hasMenuStructure else {
            return TerminalWriteInState(
                activeTarget: nil, availableTargets: [], hasBlockedDialog: parsedExcerpt != nil)
        }

        let targets: [TerminalWriteInTarget] = rawOptions.compactMap { row in
            let matchesWriteIn = isWriteInLabel(row.label) || (row.isFocused && row.hasReverseCursor)
            guard matchesWriteIn else { return nil }
            let focusKeys: [String]
            if row.isFocused {
                focusKeys = []
            } else if let digit = DialogActionPlanner.digitKey(row.number) {
                focusKeys = [digit]
            } else {
                focusKeys = []
            }
            return TerminalWriteInTarget(
                optionNumber: row.number,
                ordinal: row.number,
                label: row.label,
                program: program,
                isFocusedOnScreen: row.isFocused,
                hasActiveCursor: row.isFocused && row.hasReverseCursor,
                focusKeys: focusKeys,
                dialogFingerprint: parsedExcerpt?.fingerprint)
        }
        let active = targets.first(where: { $0.isFocusedOnScreen || $0.hasActiveCursor })
        return TerminalWriteInState(activeTarget: active, availableTargets: targets, hasBlockedDialog: true)
    }

    private static func hasDialogFooter(in screen: ANSIScreen) -> Bool {
        for row in screen.rows.suffix(6) where !row.isBlank {
            let text = row.trimmedText.lowercased()
            if text.contains("to cancel") || text.contains("to select") || text.contains("to navigate")
                || text.contains("to confirm") || text.contains("esc to ")
            {
                return true
            }
        }
        return false
    }

    private static func parseRawNumberedRow(_ row: ScreenRow) -> RawOption? {
        let characters = Array(row.text)
        var index = 0
        var column = 0
        func advance() {
            column += TerminalCellWidth.width(of: characters[index])
            index += 1
        }
        func skipBlanks() {
            while index < characters.count, ScreenRow.isBlank(characters[index]) { advance() }
        }

        skipBlanks()
        guard index < characters.count else { return nil }

        let pointers: Set<Character> = ["❯", "›", ">"]
        let scrollMarkers: Set<Character> = ["↑", "↓"]
        var isFocused = false
        var hasScrollMarker = false
        if pointers.contains(characters[index]) {
            isFocused = true
            advance()
            guard index < characters.count, ScreenRow.isBlank(characters[index]) else { return nil }
            skipBlanks()
        } else if scrollMarkers.contains(characters[index]) {
            hasScrollMarker = true
            advance()
            guard index < characters.count, ScreenRow.isBlank(characters[index]) else { return nil }
            skipBlanks()
        }

        var digits = ""
        while index < characters.count, digits.count < 2, characters[index].isASCII, characters[index].isNumber {
            digits.append(characters[index])
            advance()
        }
        guard let number = Int(digits), number > 0, index < characters.count, characters[index] == "." else {
            return nil
        }
        advance()
        guard index < characters.count, ScreenRow.isBlank(characters[index]) else { return nil }
        skipBlanks()

        var runs = DialogRowScanner.runs(of: row, from: column)
        let prefixText = runs.map(\.text).joined()
        if prefixText.count >= 4 {
            let chars = Array(prefixText.prefix(4))
            if chars[0] == "[", chars[2] == "]", ScreenRow.isBlank(chars[3]) {
                runs = DialogRowScanner.runs(of: row, from: column + 4)
            }
        }
        let hasReverseCursor = runs.contains(where: \.style.isReverse)
        let joined = ScreenRow.normalizedSpaces(runs.map(\.text).joined())
        let label = joined.components(separatedBy: " · ").first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !label.isEmpty else { return nil }
        return RawOption(
            number: number,
            rowIndex: row.index,
            label: label,
            isFocused: isFocused,
            hasScrollMarker: hasScrollMarker,
            hasReverseCursor: hasReverseCursor)
    }
}
