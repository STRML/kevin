import Foundation

/// Reads Antigravity CLI's dialogs from a visible-screen read (agy 1.5.3).
///
/// A dialog takes the input box's place at the bottom of the screen: a bold
/// title at column 0 (`Command`, `Pending edit`, `Create file`, `Question`,
/// or `Accessing workspace:` for the trust prompt), a full-width rule under
/// every title but the trust prompt's, the request, a bold question, the
/// options, and a hint row of keys over the footer. Options are numbered
/// `N. label`, the selected one drawn `> N. label`; a label too long for its
/// row continues at column 0. The trust prompt's two options have no
/// numbers. Scrollback above keeps past dialogs only as rows: an answered
/// one becomes a `● Ran …`, `● Edited …` or `? <question>` row, but a
/// declined one keeps its bold title at column 0 over `⎿  User declined the
/// tool call` (56, 69, 83, 143), and a past prompt is a bold row too. No
/// rule follows a declined title, and the rule over a past prompt is never
/// the screen's width, so the frame is the bottom-most bold title with a
/// rule of its palette under it above the last hint row, the screen's
/// width without colors.
///
/// agy's color schemes draw the title in a color (yellow 3 in the default
/// scheme, 24-bit under tokyo night, #863), so a title is never read by
/// its color. Under `NO_COLOR` agy 1.5.3 draws the same dialogs without
/// colors: the title bold, its rule plain, the selected row's `> ` plain.
/// Every other row is read by its text, so all palettes read alike.
///
/// Tab on a command's `Yes` or `No` row turns it into a note field, `> `
/// under the row, and its label into `Yes, and tell Antigravity CLI what to
/// do next` or `No, and tell Antigravity CLI what to do differently`; the
/// hint row becomes `enter Submit`. A question's `Write-in...` row, single
/// or multi-select, opens `Your answer:` under the options by its digit or
/// by Enter on the row, with `enter Submit · esc Back`; a multi-select
/// question keeps its boxes drawn above the field. Either
/// field keeps the dialog's fingerprint, so a card's step into it checks
/// against the same dialog. A dialog the parser doesn't know, or one it
/// can't read whole, holds sending as an excerpt without numbers.
enum AgyDialogParser {
    static func parse(_ screen: ANSIScreen) -> DialogParseResult {
        let agy = AgyScreen(screen)
        if let subagent = subagentApproval(screen, agy: agy) {
            return .dialog(subagent)
        }
        guard agy.composer == nil, agy.showsDialog else { return .none }
        let rows = screen.rows
        guard let frame = AgyDialogFrame(rows, columns: screen.columns) else {
            return unrecognized(
                rows, from: nil, String(localized: "Kevin can't find the top of Antigravity CLI's dialog."))
        }
        let parsed: BlockedDialog?
        if frame.title == "Pending edit" {
            parsed = fileChange(frame, rows, kind: .agyFileEdit)
        } else if frame.title == "Create file" {
            parsed = fileChange(frame, rows, kind: .agyFileCreate)
        } else if Self.isFileAccessTitle(frame.title) {
            parsed = fileAccess(frame, rows)
        } else if frame.title == "Question" {
            parsed = question(frame, rows)
        } else if frame.title == trustTitle {
            parsed = trust(frame, rows)
        } else if Self.isCommandTitle(frame.title) {
            parsed = command(frame, rows)
        } else if Self.isMCPTitle(frame.title) {
            parsed = mcpTool(frame, rows)
        } else if Self.isPlanTitle(frame.title) {
            parsed = planApproval(frame, rows)
        } else {
            parsed = nil
        }
        if let parsed { return .dialog(parsed) }
        return unrecognized(rows, from: frame.titleRow, unknownReason)
    }

    private static let unknownReason = String(
        localized: "Kevin doesn't know this Antigravity CLI dialog. Answer it with these keys or in the terminal.",
        comment: "On a Blocked card that shows an excerpt of the screen with keys to press")

    static let trustTitle = "Accessing workspace:"

    // MARK: Permissions

    private static func isCommandTitle(_ title: String) -> Bool {
        let folded = title.lowercased()
        return folded == "command" || folded.hasPrefix("command ") || folded.hasPrefix("command:")
            || folded.contains("sandbox")
    }

    private static func isMCPTitle(_ title: String) -> Bool {
        let folded = title.lowercased()
        return folded == "mcp" || folded.contains("mcp") || folded == "tool" || folded == "tool call"
            || folded == "tool permission" || folded == "call_mcp_tool"
    }

    private static func isPlanTitle(_ title: String) -> Bool {
        let folded = title.lowercased()
        return folded == "plan" || folded == "approve plan" || folded == "plan approval"
            || folded == "implementation plan" || folded == "review plan"
    }

    private static func isFileAccessTitle(_ title: String) -> Bool {
        let folded = title.lowercased()
        return folded == "file access" || folded.hasPrefix("file access ") || folded.hasPrefix("file access:")
            || folded == "read file"
    }

    private static func isCommandHeader(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return (lowered.hasPrefix("requesting permission") && lowered.hasSuffix(":"))
            || lowered == "command:" || lowered == "outside sandbox:"
    }

    private static func isFileChangeHint(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.hasPrefix(autoApproveHint)
            || lowered.hasPrefix("f full diff")
            || lowered.hasPrefix("press f ")
            || lowered.hasPrefix("f to ")
    }

    /// Reads the contiguous non-blank question block right above `firstOption`
    /// when its joined text ends with `?`.
    private static func questionBlock(
        in rows: [ScreenRow], from start: Int, before firstOption: Int
    ) -> (start: Int, text: String)? {
        var end = firstOption - 1
        while end >= start, rows[end].isBlank { end -= 1 }
        guard end >= start else { return nil }
        var top = end
        while top > start, !rows[top - 1].isBlank, !isCommandHeader(rows[top - 1].trimmedText) {
            top -= 1
        }
        let text = rows[top...end].map(\.trimmedText).filter { !$0.isEmpty }.joined(separator: " ")
        guard text.hasSuffix("?") else { return nil }
        return (top, text)
    }

    /// `Requesting permission for:`, the command on rows indented three
    /// cells, `Run this command?` (or outside-sandbox wording such as
    /// `Run this command outside the sandbox?` / `Allow this command?`), then
    /// permission options.
    private static func command(_ frame: AgyDialogFrame, _ rows: [ScreenRow]) -> BlockedDialog? {
        let content = frame.content
        guard let firstOption = content.firstIndex(where: {
            DialogRowScanner.numberedOption(in: rows[$0], pointer: ">")?.number == 1
        }),
            let sheet = AgyOptionSheet(rows, in: firstOption..<frame.hintRow, amendable: true),
            let options = permissionOptions(sheet),
            let (questionStart, asked) = questionBlock(in: rows, from: content.lowerBound, before: firstOption),
            questionStart > content.lowerBound
        else { return nil }
        let headerRow = (content.lowerBound..<questionStart).first { isCommandHeader(rows[$0].trimmedText) }
        let bodyStart = headerRow.map { $0 + 1 } ?? content.lowerBound
        guard bodyStart < questionStart else { return nil }
        let written = (bodyStart..<questionStart).filter { !rows[$0].isBlank }
        guard let firstRow = written.first else { return nil }
        // A blank line inside a command draws as a blank row, so the command
        // runs on where the row after it keeps the indent. A line too long for
        // its row continues at column 0.
        let commandRows = written.prefix { row in
            row == firstRow || !rows[row - 1].isBlank || (rows[row].indent ?? 0) >= commandIndent
        }
        // Reject screens with unconsumed non-blank rows before the question
        // (such as a space-wrapped payload or column-0 hidden mark after a blank
        // row) so command text is never dropped silently with isRequestCut=false.
        let trailingRows = written.dropFirst(commandRows.count)
        guard trailingRows.isEmpty
            || (trailingRows.count == 1
                && rows[trailingRows[trailingRows.startIndex]].trimmedText == outsideSandboxNotice)
        else { return nil }
        var commandLines = commandRows.map { rows[$0].trimmedText }
        // agy 1.6.7 ends a truncated command with `⋯ (N lines hidden)`.
        var hiddenMark: String?
        if let last = commandLines.last, last.wholeMatch(of: /⋯ \(\d+ lines? hidden\)/) != nil {
            hiddenMark = last
            commandLines.removeLast()
        }
        let command = commandLines.joined(separator: " ")
        guard !command.isEmpty else { return nil }
        var subject = DialogSubject()
        // A command too long for its rows ends in `…` or truncates mid-string.
        let endsWithEllipsis = command.hasSuffix("…")
        subject.isRequestCut = hiddenMark != nil || endsWithEllipsis || command.contains("…")
        subject.command =
            endsWithEllipsis ? String(command.dropLast()).trimmingCharacters(in: .whitespaces) : command
        return dialog(
            .agyCommand, title: asked, body: [hiddenMark.map { "\(command) \($0)" } ?? command], progress: nil, options: options,
            focus: sheet.focus, frame: frame, subject: subject, optionRows: sheet.rows.map(\.screenRows))
    }

    /// MCP / tool permission dialog (`MCP`, `MCP Tool`, `Tool`, `call_mcp_tool`).
    private static func mcpTool(_ frame: AgyDialogFrame, _ rows: [ScreenRow]) -> BlockedDialog? {
        let content = frame.content
        guard let firstOption = content.firstIndex(where: {
            DialogRowScanner.numberedOption(in: rows[$0], pointer: ">")?.number == 1
        }),
            let sheet = AgyOptionSheet(rows, in: firstOption..<frame.hintRow, amendable: false),
            let options = permissionOptions(sheet)
        else { return nil }
        let question = questionBlock(in: rows, from: content.lowerBound, before: firstOption)
        let bodyEnd = question?.start ?? firstOption
        let title = question?.text ?? frame.title
        var requestLines = rows[content.lowerBound..<bodyEnd].map(\.trimmedText).filter { !$0.isEmpty }
        if requestLines.count > 1, let first = requestLines.first, isCommandHeader(first) {
            requestLines.removeFirst()
        }
        guard !requestLines.isEmpty else { return nil }
        let summary = requestLines.joined(separator: " ")
        var subject = DialogSubject()
        subject.toolName = "call_mcp_tool"
        let endsWithEllipsis = summary.hasSuffix("…")
        subject.isRequestCut = endsWithEllipsis || summary.contains("…")
        subject.command =
            endsWithEllipsis ? String(summary.dropLast()).trimmingCharacters(in: .whitespaces) : summary
        return dialog(
            .agyCommand, title: title, body: [summary], progress: nil, options: options,
            focus: sheet.focus, frame: frame, subject: subject, optionRows: sheet.rows.map(\.screenRows))
    }

    /// Plan approval dialog (`Plan`, `Approve plan`, `Implementation plan`).
    private static func planApproval(_ frame: AgyDialogFrame, _ rows: [ScreenRow]) -> BlockedDialog? {
        let content = frame.content
        guard let firstOption = content.firstIndex(where: {
            DialogRowScanner.numberedOption(in: rows[$0], pointer: ">")?.number == 1
        }),
            let sheet = AgyOptionSheet(rows, in: firstOption..<frame.hintRow, amendable: false),
            let options = permissionOptions(sheet)
        else { return nil }
        let question = questionBlock(in: rows, from: content.lowerBound, before: firstOption)
        let bodyEnd = question?.start ?? firstOption
        let title = question?.text ?? frame.title
        let bodyLines = rows[content.lowerBound..<bodyEnd].map(\.trimmedText).filter { !$0.isEmpty }
        var subject = DialogSubject()
        subject.toolName = "plan"
        subject.command = bodyLines.first
        return dialog(
            .agyCommand, title: title, body: bodyLines.isEmpty ? [title] : bodyLines, progress: nil,
            options: options, focus: sheet.focus, frame: frame, subject: subject,
            optionRows: sheet.rows.map(\.screenRows))
    }

    private static let commandQuestion = "Run this command?"
    private static let outsideSandboxNotice = "This command will run outside the sandbox."
    private static let commandIndent = 3

    /// The file's path, cut at the screen's edge or with `…`, with agy's
    /// `+N -N` count beside it when it fits; the changed lines, `N  -  old`
    /// and `N  +  new` on red and green, padded to the edge, where a long one
    /// is cut; on an edit `shift+tab to auto-approve file edits` or `f full
    /// diff`, which are hints and not options; the question; then permission
    /// options.
    private static func fileChange(_ frame: AgyDialogFrame, _ rows: [ScreenRow], kind: BlockedDialogKind)
        -> BlockedDialog?
    {
        let asked = kind == .agyFileEdit ? editQuestion : createQuestion
        let content = frame.content
        guard let pathRow = content.first(where: { !rows[$0].isBlank }),
            let firstOption = content.firstIndex(where: {
                DialogRowScanner.numberedOption(in: rows[$0], pointer: ">")?.number == 1
            }),
            pathRow < firstOption,
            let sheet = AgyOptionSheet(rows, in: firstOption..<frame.hintRow, amendable: false),
            let options = permissionOptions(sheet)
        else { return nil }
        let questionStart: Int
        let questionText: String
        if let exact = content.firstIndex(where: { $0 > pathRow && $0 < firstOption && rows[$0].trimmedText == asked }) {
            questionStart = exact
            questionText = asked
        } else if let block = questionBlock(in: rows, from: pathRow + 1, before: firstOption) {
            questionStart = block.start
            questionText = block.text
        } else {
            return nil
        }
        // The path is the bold run, under `NO_COLOR` too; the counts follow
        // in their own colors.
        let bold = rows[pathRow].visibleRuns.filter { $0.style.isBold }
        let path: String
        let pathEnd: Int
        if let last = bold.last {
            path = bold.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            pathEnd = last.endColumn - last.text.reversed().prefix(while: ScreenRow.isBlank).count
        } else {
            let trimmed = rows[pathRow].trimmedText
            path = trimmed.replacing(/\s+\+\d+(?:\s+-\d+)?$/, with: "").trimmingCharacters(in: .whitespaces)
            pathEnd = rows[pathRow].contentWidth
        }
        guard !path.isEmpty else { return nil }
        let changeRows = rows[(pathRow + 1)..<questionStart].filter {
            !$0.isBlank && !Self.isFileChangeHint($0.trimmedText)
        }
        let changes = changeRows.map(\.trimmedText)
        var subject = DialogSubject()
        subject.filePath = path
        subject.isRequestCut = path.contains("…") || pathEnd >= frame.edge
        subject.cutChanges = Set(changeRows.indices.filter { changeRows[$0].contentWidth >= frame.edge })
        return dialog(
            kind, title: questionText, body: [path] + changes, progress: nil, options: options, focus: sheet.focus,
            frame: frame, subject: subject, optionRows: sheet.rows.map(\.screenRows))
    }

    private static let editQuestion = "Accept this file edit?"
    private static let createQuestion = "Allow creation of this file?"
    private static let autoApproveHint = "shift+tab"

    /// `File access` dialog: `<Action>: <path>` (e.g. `Read: /path/to/file`,
    /// wrapped across rows), optional explanation lines, `Allow access to this
    /// file?`, and numbered permission options (`Yes, allow access`, `No, deny
    /// access`, etc.).
    private static func fileAccess(_ frame: AgyDialogFrame, _ rows: [ScreenRow]) -> BlockedDialog? {
        let content = frame.content
        guard let firstOption = content.firstIndex(where: {
            DialogRowScanner.numberedOption(in: rows[$0], pointer: ">")?.number == 1
        }),
            let sheet = AgyOptionSheet(rows, in: firstOption..<frame.hintRow, amendable: false),
            let options = permissionOptions(sheet),
            let (questionStart, asked) = questionBlock(in: rows, from: content.lowerBound, before: firstOption),
            questionStart > content.lowerBound
        else { return nil }
        let blocks = Array(content.lowerBound..<questionStart).split { rows[$0].isBlank }.filter { !$0.isEmpty }
        guard let targetBlock = blocks.first, let firstRowIndex = targetBlock.first else { return nil }

        let (action, firstRemainder) = Self.splitFileAccessAction(rows[firstRowIndex].trimmedText)
        var pathPieces: [(text: String, row: ScreenRow)] = [(firstRemainder, rows[firstRowIndex])]
        for rowIndex in targetBlock.dropFirst() {
            pathPieces.append((rows[rowIndex].trimmedText, rows[rowIndex]))
        }
        let path = Self.joinWrappedPath(pathPieces, edge: frame.edge)
        guard !path.isEmpty else { return nil }

        let extraBlocks = blocks.dropFirst().map { block in
            block.map { rows[$0].trimmedText }.filter { !$0.isEmpty }.joined(separator: " ")
        }.filter { !$0.isEmpty }

        var subject = DialogSubject()
        subject.toolName = action
        subject.filePath = path
        subject.isRequestCut = path.contains("…")
        let summaryLine = action.map { "\($0): \(path)" } ?? path
        return dialog(
            .agyFileAccess, title: asked, body: [summaryLine] + extraBlocks, progress: nil, options: options,
            focus: sheet.focus, frame: frame, subject: subject, optionRows: sheet.rows.map(\.screenRows))
    }

    private static let fileAccessActions: Set<String> = [
        "read", "view", "write", "edit", "create", "delete", "remove",
        "list", "search", "glob", "grep", "access", "file", "path",
    ]

    private static func splitFileAccessAction(_ text: String) -> (action: String?, path: String) {
        guard let colon = text.firstIndex(of: ":") else { return (nil, text) }
        let rawAction = text[..<colon].trimmingCharacters(in: .whitespaces)
        guard rawAction.count >= 2, fileAccessActions.contains(rawAction.lowercased()) else {
            return (nil, text)
        }
        let remainder = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (rawAction, remainder)
    }

    private static func joinWrappedPath(_ pieces: [(text: String, row: ScreenRow)], edge: Int) -> String {
        var result = ""
        var previousRow: ScreenRow?
        for (piece, row) in pieces {
            guard !piece.isEmpty else { continue }
            if result.isEmpty {
                result = piece
            } else if let prev = previousRow {
                let joinsDirectly = result.hasSuffix("/") || result.hasSuffix("\\") || result.hasSuffix("-")
                    || piece.hasPrefix("/") || piece.hasPrefix("\\")
                    || (edge > 0 && prev.contentWidth >= edge - 1)
                result += joinsDirectly ? piece : " " + piece
            }
            previousRow = row
        }
        return result
    }

    /// What an Antigravity CLI permission option does, supporting both
    /// `Yes`/`No` labels and verb labels (`Allow`, `Allow once`, `Always allow`,
    /// `Approve`, `Accept`, `Deny`, `Reject`, `Cancel`, `Skip`, etc.).
    static func permissionRole(for label: String) -> DialogOptionRole? {
        let (stripped, shortcut) = DialogRowScanner.splitShortcut(label)
        let folded = stripped.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        if matchesPrefixOrExact(folded, phrases: declinePhrases) {
            return .decline
        }
        guard matchesPrefixOrExact(folded, phrases: approvePhrases) else { return nil }
        if agyModeSwitchPhrases.contains(where: folded.contains) {
            return .approveModeSwitch
        }
        if folded.hasPrefix("always ") || agyPersistentPhrases.contains(where: folded.contains)
            || shortcut == "a" || shortcut == "p"
        {
            return .approvePersistent
        }
        return .approve
    }

    private static let declinePhrases = [
        "no", "deny", "reject", "cancel", "decline", "skip", "don't allow", "do not allow",
        "never allow", "disallow", "refuse", "block",
    ]
    private static let approvePhrases = [
        "yes", "allow", "always allow", "always approve", "always accept", "always grant",
        "approve", "accept", "proceed", "permit",
    ]
    private static let agyModeSwitchPhrases = [
        "switch to auto mode", "switch to accept edits", "use auto mode", "auto-accept edits",
        "bypass permissions",
    ]
    private static let agyPersistentPhrases = [
        "don't ask again", "always allow", "always approve", "always accept", "always grant",
        "for this session", "in this conversation", "for this conversation", "from this project",
        "allow this host", "keep allowing", "in the future", "persist to ", "for this server",
        "for this tool",
    ]

    private static func matchesPrefixOrExact(_ folded: String, phrases: [String]) -> Bool {
        for phrase in phrases {
            if folded == phrase
                || folded.hasPrefix(phrase + ",")
                || folded.hasPrefix(phrase + " ")
                || folded.hasPrefix(phrase + ":")
            {
                return true
            }
        }
        return false
    }

    /// A permission's options by their labels; a row agy hasn't been seen
    /// to draw leaves the dialog to the generic card. `No` ends the turn:
    /// agy records `User declined the tool call` and stops.
    private static func permissionOptions(_ sheet: AgyOptionSheet) -> [DialogOption]? {
        var options: [DialogOption] = []
        for row in sheet.rows {
            guard let number = row.number, let role = permissionRole(for: row.label)
            else { return nil }
            options.append(
                DialogOption(
                    ordinal: options.count + 1, number: number, label: row.label,
                    detail: role == .decline ? String(localized: "Ends the turn") : nil, role: role,
                    isFocused: row.isFocused))
        }
        let roles = Set(options.map(\.role))
        guard roles.contains(.approve), roles.contains(.decline) else { return nil }
        return options
    }

    // MARK: Questions

    /// `Question N/M: <text>`, then the answers and `Write-in...` last. A
    /// multi-select question marks its answers `[ ]` or `[x]`; an answer
    /// the agent recommends starts `(Recommended) `, which the card shows
    /// as a detail, as the transcript's question does.
    private static func question(_ frame: AgyDialogFrame, _ rows: [ScreenRow]) -> BlockedDialog? {
        let content = frame.content
        guard let head = content.first(where: { !rows[$0].isBlank }),
            let match = rows[head].trimmedText.wholeMatch(of: /Question (\d+)\/(\d+): (.+)/)
        else { return nil }
        var text = String(match.3)
        var index = head + 1
        // A question too long for its row continues until a blank row.
        while index < frame.hintRow, !rows[index].isBlank,
            DialogRowScanner.numberedOption(in: rows[index], pointer: ">") == nil
        {
            text += " " + rows[index].trimmedText
            index += 1
        }
        guard let sheet = AgyOptionSheet(
            rows, in: index..<frame.hintRow, amendable: false, allowsScroll: true, allowsWriteIn: true)
        else { return nil }
        let totalRows = sheet.hiddenAbove + sheet.rows.count + sheet.hiddenBelow
        if sheet.hiddenBelow == 0 {
            guard let last = sheet.rows.last, last.label == writeIn else { return nil }
        }
        var options: [DialogOption] = []
        for row in sheet.rows {
            guard let number = row.number else { return nil }
            if row.label == writeIn {
                guard sheet.hiddenBelow == 0, row.ordinal == totalRows else { return nil }
                options.append(
                    DialogOption(
                        ordinal: row.ordinal, number: number, label: writeIn, role: .otherText,
                        isFocused: row.isFocused, input: .placeholder(writeIn)))
                continue
            }
            var label = row.label
            var checked: Bool?
            if let box = label.wholeMatch(of: /\[([ x])\] (.*)/) {
                checked = box.1 == "x"
                label = String(box.2)
            }
            var detail: String?
            if label.hasPrefix(recommended) {
                label = String(label.dropFirst(recommended.count))
                detail = String(
                    localized: "Recommended", comment: "Under the answer the agent recommends on a question card")
            }
            options.append(
                DialogOption(
                    ordinal: row.ordinal, number: number, label: label, detail: detail, role: .answer,
                    isFocused: row.isFocused, isChecked: checked))
        }
        // A question is single-select or multi-select throughout.
        let boxes = options.filter { $0.role == .answer }.map { $0.isChecked != nil }
        if boxes.isEmpty {
            guard sheet.hiddenAbove > 0 else { return nil }
        } else {
            guard Set(boxes).count == 1 else { return nil }
        }
        var focus = sheet.focus
        focus.checked = Set(options.filter { $0.isChecked == true }.map(\.ordinal))
        var subject = DialogSubject()
        subject.question = text
        subject.hiddenOptionsAbove = sheet.hiddenAbove
        subject.hiddenOptionsBelow = sheet.hiddenBelow
        let hintText = rows[frame.hintRow].trimmedText.lowercased()
        subject.isMultiSelectHint = hintText.contains("space ")
        let isScrolled = sheet.hiddenAbove > 0 || sheet.hiddenBelow > 0
        return dialog(
            .agyQuestion, title: text, body: [text], progress: "Question \(match.1)/\(match.2)", options: options,
            focus: focus, frame: frame, subject: subject, optionRows: sheet.rows.map(\.screenRows),
            scrolledOptionCount: isScrolled ? totalRows : nil)
    }

    private static let writeIn = "Write-in..."
    private static let recommended = "(Recommended) "

    // MARK: Trust

    /// At start in a folder agy doesn't trust yet: the folder in bold,
    /// wrapped over as many rows as it takes, the question, agy's note, and
    /// two unnumbered options, `Yes, I trust this folder` and `No, exit`,
    /// the unselected one muted (plain under `NO_COLOR`). Trusting writes the
    /// folder into agy's settings; `No, exit` quits agy.
    private static func trust(_ frame: AgyDialogFrame, _ rows: [ScreenRow]) -> BlockedDialog? {
        let content = Array(frame.content)
        let blocks = content.split { rows[$0].isBlank }.map(Array.init)
        guard blocks.count == 4 else { return nil }
        // A long path wraps wherever the row ends, so its rows join as they are.
        let path = blocks[0].map { rows[$0].trimmedText }.joined()
        let question = blocks[1].map { rows[$0].trimmedText }.joined(separator: " ")
        let note = blocks[2].map { rows[$0].trimmedText }.joined(separator: " ")
        guard question == trustQuestion, !path.isEmpty else { return nil }
        var options: [DialogOption] = []
        for index in blocks[3] {
            let row = rows[index]
            let isFocused = row.trimmedText.hasPrefix(">")
            let label =
                isFocused ? String(row.trimmedText.dropFirst()).trimmingCharacters(in: .whitespaces) : row.trimmedText
            let role: DialogOptionRole
            switch label {
            case "Yes, I trust this folder": role = .trust
            case "No, exit": role = .exitProgram
            default: return nil
            }
            options.append(
                DialogOption(ordinal: options.count + 1, number: nil, label: label, role: role, isFocused: isFocused))
        }
        guard Set(options.map(\.role)) == [.trust, .exitProgram],
            options.filter(\.isFocused).count == 1
        else { return nil }
        var subject = DialogSubject()
        subject.workspacePath = path
        let focus = DialogFocusState(focusedOrdinal: options.first(where: \.isFocused)?.ordinal)
        return dialog(
            .agyWorkspaceTrust, title: trustTitle, body: [path, question, note], progress: nil, options: options,
            focus: focus, frame: frame, subject: subject, optionRows: blocks[3].map { [$0] })
    }

    private static let trustQuestion = "Do you trust the contents of this project?"

    // MARK: Subagent approval

    /// Inline subagent approval card drawn above the live `>` composer:
    /// ```
    /// │ self needs approval for Bash
    /// │ ────────────────────────────────────────────
    /// │
    /// │ ● Bash(command...)
    /// │
    /// │ ctrl+k approve · alt+j manage
    /// ```
    private static func subagentApproval(_ screen: ANSIScreen, agy: AgyScreen) -> BlockedDialog? {
        let rows = screen.rows
        let searchEnd = agy.composer?.topRule ?? rows.count
        guard searchEnd > 0 else { return nil }

        guard let approveRow = (0..<searchEnd).last(where: { index in
            guard let stripped = strippedBorderText(rows[index]) else { return false }
            let lowered = stripped.lowercased()
            return lowered.contains("ctrl+k") && lowered.contains("approve")
        }) else { return nil }

        var cardEnd = approveRow
        var hintParts = [strippedBorderText(rows[approveRow]) ?? ""]
        if approveRow + 1 < searchEnd,
           let nextStripped = strippedBorderText(rows[approveRow + 1]),
           nextStripped.lowercased().contains("alt+j") && nextStripped.lowercased().contains("manage")
        {
            cardEnd = approveRow + 1
            hintParts.append(nextStripped)
        }

        // Only match an active card sitting directly above the composer (or screen bottom),
        // never a stale approval block scrolled up into transcript history.
        let trailingEnd: Int
        if agy.composer != nil {
            trailingEnd = searchEnd
        } else if let composerTop = (cardEnd + 1..<searchEnd).first(where: { index in
            isSubagentCardRule(rows[index].trimmedText)
                && ((index + 1)..<min(searchEnd, index + 4)).contains(where: { rows[$0].trimmedText.hasPrefix(">") })
        }) {
            trailingEnd = composerTop
        } else {
            trailingEnd = searchEnd
        }
        for index in (cardEnd + 1)..<trailingEnd {
            if !rows[index].isBlank { return nil }
        }

        var cardTop = approveRow
        while cardTop > 0, strippedBorderText(rows[cardTop - 1]) != nil {
            cardTop -= 1
        }
        guard cardTop < approveRow else { return nil }

        let strippedRows = (cardTop..<approveRow).map { strippedBorderText(rows[$0]) ?? "" }
        let headerEnd = strippedRows.firstIndex(where: { $0.isEmpty || isSubagentCardRule($0) }) ?? strippedRows.count
        guard headerEnd > 0 else { return nil }
        let headerText = strippedRows[..<headerEnd].joined(separator: " ")
        guard let marker = headerText.range(of: " needs approval for ", options: .caseInsensitive) else {
            return nil
        }
        let agentName = headerText[..<marker.lowerBound].trimmingCharacters(in: .whitespaces)
        let toolName = headerText[marker.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !agentName.isEmpty, !toolName.isEmpty else { return nil }
        let title = "\(agentName) needs approval for \(toolName)"

        var bodyStart = headerEnd
        while bodyStart < strippedRows.count,
              strippedRows[bodyStart].isEmpty || isSubagentCardRule(strippedRows[bodyStart])
        {
            bodyStart += 1
        }
        let bodyBlocks = strippedRows[bodyStart...]
            .split(whereSeparator: { $0.isEmpty || isSubagentCardRule($0) })
            .map { block in
                block.map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
            }
            .filter { !$0.isEmpty }
        let body = bodyBlocks.isEmpty ? [title] : bodyBlocks

        var subject = DialogSubject()
        subject.toolName = toolName
        let rawDetail = bodyBlocks.joined(separator: "\n")
        let detail = rawDetail.hasPrefix("● ")
            ? String(rawDetail.dropFirst(2))
            : rawDetail.hasPrefix("• ")
                ? String(rawDetail.dropFirst(2))
                : rawDetail
        let loweredTool = toolName.lowercased()
        if loweredTool == "bash" || loweredTool == "run_command" {
            subject.command = Self.unwrapToolCall(detail, toolName: toolName)
        } else if !detail.isEmpty {
            subject.command = nil
        }

        let combinedHint = hintParts.joined(separator: " ").lowercased()
        var options = [
            DialogOption(
                ordinal: 1, number: nil, label: String(localized: "Approve"),
                shortcut: "ctrl+k", role: .approve, isFocused: true)
        ]
        if combinedHint.contains("alt+j") && combinedHint.contains("manage") {
            options.append(
                DialogOption(
                    ordinal: 2, number: nil, label: String(localized: "Manage"),
                    shortcut: "alt+j", role: .answer, isFocused: false))
        }

        return BlockedDialog(
            kind: .agySubagentApproval,
            title: title,
            sourceSuffix: nil,
            positionLabel: nil,
            body: body,
            progress: nil,
            options: options,
            rows: cardTop..<(cardEnd + 1),
            fingerprint: DialogFingerprint(
                program: .agy,
                kind: .agySubagentApproval,
                title: title,
                sourceSuffix: nil,
                body: body,
                progress: nil,
                options: options),
            focus: DialogFocusState(focusedOrdinal: 1),
            subject: subject,
            terminalChoices: [])
    }

    private static func strippedBorderText(_ row: ScreenRow) -> String? {
        let trimmed = row.trimmedText
        guard let first = trimmed.first, first == "│" || first == "┃" else { return nil }
        return trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
    }

    private static func isSubagentCardRule(_ text: String) -> Bool {
        guard text.count >= 4 else { return false }
        return text.allSatisfy { $0 == "─" || $0 == "━" || $0 == "-" }
    }

    private static func unwrapToolCall(_ text: String, toolName: String) -> String {
        let prefix = "\(toolName)("
        if text.lowercased().hasPrefix(prefix.lowercased()), text.hasSuffix(")") {
            let inner = text.dropFirst(prefix.count).dropLast()
            let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return text
    }

    // MARK: Building

    private static func dialog(
        _ kind: BlockedDialogKind, title: String, body: [String], progress: String?, options: [DialogOption],
        focus: DialogFocusState, frame: AgyDialogFrame, subject: DialogSubject, optionRows: [[Int]],
        scrolledOptionCount: Int? = nil
    ) -> BlockedDialog {
        BlockedDialog(
            kind: kind, title: title, sourceSuffix: nil, positionLabel: nil, body: body, progress: progress,
            options: options, rows: frame.titleRow..<(frame.hintRow + 1),
            fingerprint: DialogFingerprint(
                program: .agy, kind: kind, title: title, sourceSuffix: nil, body: body, progress: progress,
                options: options, scrolledOptionCount: scrolledOptionCount),
            focus: focus, subject: subject, terminalChoices: TerminalDialogSpan.options(optionRows))
    }

    /// The dialog's rows from its title, or the screen's last rows when no
    /// title shows, down to the hint row; the excerpt's fingerprint leaves
    /// out the selection marker and the hints, which move as keys go in.
    private static func unrecognized(_ rows: [ScreenRow], from top: Int?, _ reason: String) -> DialogParseResult {
        let visible = rows.indices.filter { !rows[$0].isBlank }
        let hint = visible.last { AgyDialogFrame.isHint(rows[$0]) }
        let end = hint.map { $0 + 1 } ?? rows.count
        let start = top ?? max(0, (visible.suffix(excerptRows).first ?? 0))
        let excerpt = Array(rows[start..<max(start, end)])
        let content = excerpt.filter { !AgyDialogFrame.isHint($0) }.map { row in
            row.text.hasPrefix("> ") ? "  " + row.text.dropFirst(2) : row.text
        }
        return .unrecognized(
            GenericDialogExcerpt(
                rows: excerpt, numbered: numberedOptions(in: excerpt), reason: reason,
                fingerprint: DialogFingerprint(program: .agy, excerptRows: content)))
    }

    /// Scans the contiguous `1...N` numbered option block in an unrecognized
    /// Antigravity CLI dialog so unseen prompts still get clickable buttons.
    /// Returns empty when an inline text field is open, since digits would
    /// be typed into the field.
    private static func numberedOptions(in excerpt: [ScreenRow]) -> [Int: String] {
        let body = excerpt.filter { !AgyDialogFrame.isHint($0) }
        if body.contains(where: { row in
            let text = row.trimmedText
            return text == "Your answer:" || (row.indent == 4 && text.hasPrefix(">"))
        }) {
            return [:]
        }
        var numbered: [Int: String] = [:]
        var order: [Int] = []
        var hasPointer = false
        var currentNumber: Int?
        var previousWasBlank = true
        for row in body {
            if row.isBlank {
                previousWasBlank = true
                continue
            }
            if let option = DialogRowScanner.numberedOption(in: row, pointer: ">") {
                if option.number == 1 {
                    numbered = [:]
                    order = []
                    hasPointer = false
                }
                if option.number == order.count + 1 {
                    let label = row.text(from: option.labelColumn).trimmingCharacters(in: .whitespaces)
                    numbered[option.number] = label
                    order.append(option.number)
                    if option.isPointed { hasPointer = true }
                    currentNumber = option.number
                } else {
                    currentNumber = nil
                }
                previousWasBlank = false
            } else if let active = currentNumber, !previousWasBlank,
                let indent = row.indent, indent >= 0, !(indent == 4 && row.trimmedText.hasPrefix(">"))
            {
                let part = row.trimmedText
                if !part.isEmpty {
                    let head = numbered[active] ?? ""
                    numbered[active] = head.isEmpty ? part : head + " " + part
                }
                previousWasBlank = false
            } else {
                currentNumber = nil
                previousWasBlank = false
            }
        }
        guard !numbered.isEmpty, hasPointer else { return [:] }
        return numbered
    }

    /// How many rows an excerpt without a title keeps.
    private static let excerptRows = 24
}

/// Where an Antigravity CLI dialog lies: its title, and the hint row that
/// ends it over the footer.
private struct AgyDialogFrame {
    let title: String
    let titleRow: Int
    /// The first row of the request, past the rule.
    let contentStart: Int
    let hintRow: Int
    /// The dialog's right edge: where its rule ends, the pane's width. The
    /// trust prompt has no rule, so it takes the widest row.
    let edge: Int

    var content: Range<Int> { contentStart..<hintRow }

    /// The bottom-most title: bold in a color from column 0 over a rule in
    /// a color, or under `NO_COLOR` bold without color over a plain rule
    /// the screen's width, with no rule under the trust prompt's. A title
    /// the parser doesn't know still frames the dialog, so its excerpt
    /// starts at the title.
    init?(_ rows: [ScreenRow], columns: Int) {
        guard let hint = rows.indices.last(where: { Self.isHint(rows[$0]) }) else { return nil }
        for index in stride(from: hint - 1, through: 0, by: -1) {
            let row = rows[index]
            let title = row.trimmedText
            if title == AgyDialogParser.trustTitle {
                self.init(
                    title: title, titleRow: index, contentStart: index + 1, hintRow: hint,
                    edge: rows.map(\.contentWidth).max() ?? 0)
                return
            }
            guard let palette = Self.titlePalette(row) else { continue }
            // A past prompt's rule is at most 60 columns (or columns - 3 on
            // narrower screens), so a bold row over it never frames a dialog
            // without colors. Under NO_COLOR, capping the required width at 61
            // still rejects every past prompt rule while tolerating wide rows
            // that stretch `columns`.
            let ruleWidth = palette == .colored ? 8 : min(AgyScreen.ruleWidth(columns: columns), 61)
            guard index + 1 < hint, AgyScreen.rulePalette(rows[index + 1], width: ruleWidth) == palette
            else { continue }
            var topRow = index
            var titleParts = [title]
            while topRow > 0,
                let previousPalette = Self.titlePalette(rows[topRow - 1]),
                previousPalette == palette,
                AgyScreen.rulePalette(rows[topRow - 1], width: 8) == nil,
                rows[topRow - 1].contentWidth >= max(8, columns - 4)
            {
                topRow -= 1
                titleParts.insert(rows[topRow].trimmedText, at: 0)
            }
            self.init(
                title: titleParts.joined(separator: " "), titleRow: topRow, contentStart: index + 2, hintRow: hint,
                edge: rows[index + 1].contentWidth)
            return
        }
        return nil
    }

    private init(title: String, titleRow: Int, contentStart: Int, hintRow: Int, edge: Int) {
        self.title = title
        self.titleRow = titleRow
        self.contentStart = contentStart
        self.hintRow = hintRow
        self.edge = edge
    }

    /// A title's palette: bold from column 0 (one or more runs), in a color
    /// or without any.
    private static func titlePalette(_ row: ScreenRow) -> AgyScreen.Palette? {
        let visible = row.visibleRuns
        guard let first = visible.first, first.column == 0, first.style.isBold else { return nil }
        let text = row.trimmedText
        guard !text.isEmpty, !text.hasPrefix(">"), !text.hasPrefix("●"), !text.hasPrefix("⎿") else { return nil }
        if first.style.foreground != nil { return .colored }
        if row.indent == 0, first.style == ScreenStyle(isBold: true),
            visible.allSatisfy({ $0.style.foreground == nil })
        {
            return .colorless
        }
        return nil
    }

    /// A dialog's hint row: `↑/↓ Navigate · …`, `enter Submit` while one of
    /// its fields has the keyboard, or `f full diff` on file diffs.
    static func isHint(_ row: ScreenRow) -> Bool {
        AgyScreen.isDialogHint(row.trimmedText)
    }
}

/// A dialog's numbered options, wrapped labels joined, and the field Tab or
/// `Write-in...` opens under them.
private struct AgyOptionSheet {
    struct Row {
        var screenRows: [Int]
        let ordinal: Int
        let number: Int?
        let label: String
        let isFocused: Bool
    }

    let rows: [Row]
    let focus: DialogFocusState
    let hiddenAbove: Int
    let hiddenBelow: Int

    /// - Parameter amendable: A command's rows, which Tab can turn into a
    ///   note field.
    /// - Parameter allowsScroll: Question sheets can scroll long option lists
    ///   behind `↑ N more` / `↓ N more` indicators.
    /// - Parameter allowsWriteIn: Question sheets can open a `Your answer:`
    ///   write-in field under the options.
    init?(
        _ screen: [ScreenRow], in range: Range<Int>, amendable: Bool,
        allowsScroll: Bool = false, allowsWriteIn: Bool = false
    ) {
        var rows: [Row] = []
        var labels: [String] = []
        var focused: Int?
        var field: (ordinal: Int, text: [String])?
        var answerField: [String]?
        var hiddenAbove = 0
        var hiddenBelow = 0
        var index = range.lowerBound
        while index < range.upperBound {
            let row = screen[index]
            if answerField != nil {
                // `Your answer:` is the last block over the hint, so a row
                // under it is typed text, even one that reads `1. mango`.
                if !row.isBlank { answerField?.append(row.trimmedText) }
                index += 1
                continue
            }
            let text = row.trimmedText
            if allowsScroll, rows.isEmpty, hiddenAbove == 0,
                let above = Self.scrollIndicator(text, arrow: "↑")
            {
                hiddenAbove = above
                index += 1
                continue
            }
            if allowsScroll, !rows.isEmpty, hiddenBelow == 0, field == nil,
                let below = Self.scrollIndicator(text, arrow: "↓")
            {
                hiddenBelow = below
                index += 1
                continue
            }
            if let option = DialogRowScanner.numberedOption(in: row, pointer: ">") {
                guard hiddenBelow == 0, option.number == hiddenAbove + rows.count + 1 else { return nil }
                let isFocused = option.isPointed
                if isFocused {
                    guard focused == nil else { return nil }
                    focused = option.number
                }
                rows.append(Row(screenRows: [row.index], ordinal: option.number, number: option.number, label: "", isFocused: isFocused))
                labels.append(row.text(from: option.labelColumn).trimmingCharacters(in: .whitespaces))
                index += 1
                continue
            }
            if row.isBlank {
                index += 1
                continue
            }
            if amendable, field == nil, !rows.isEmpty, row.indent == 4, text.hasPrefix(">") {
                // The note field under the row Tab turned into one.
                field = (rows.count, [String(text.dropFirst()).trimmingCharacters(in: .whitespaces)])
            } else if allowsWriteIn, text == "Your answer:", !rows.isEmpty {
                answerField = []
            } else if let open = field, open.ordinal == rows.count {
                field?.text.append(text)
            } else if !rows.isEmpty, field == nil, AgyDialogFrame.isHint(row) {
                // Secondary hint rows (such as `f full diff`) above the final hint row.
                index += 1
                continue
            } else if !rows.isEmpty, hiddenBelow == 0, let indent = row.indent, indent >= 0,
                !(indent == 4 && text.hasPrefix(">")),
                !(allowsWriteIn && text == "Your answer:"),
                !screen[index - 1].isBlank
                    || (amendable && Self.hasOption(numbered: rows.count + 1, in: screen[index..<range.upperBound]))
            {
                // A label too long for its row continues at column 0 or indented.
                // A command's `Yes, and always allow …` label quotes the command,
                // blank lines included, so it runs on until the next option.
                rows[rows.count - 1].screenRows.append(row.index)
                labels[labels.count - 1] += " " + text
            } else {
                return nil
            }
            index += 1
        }
        guard !rows.isEmpty else { return nil }
        var focus = DialogFocusState(focusedOrdinal: focused)
        if let field {
            guard focused == field.ordinal else { return nil }
            focus.feedbackOrdinal = field.ordinal
            let typed = field.text.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            focus.inputText = typed.isEmpty ? nil : typed
            let label = labels[field.ordinal - 1]
            guard let original = Self.amended[label] else { return nil }
            labels[field.ordinal - 1] = original
        }
        if let answerField, let focused {
            focus.feedbackOrdinal = focused
            let typed = answerField.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            focus.inputText = typed.isEmpty ? nil : typed
        }
        self.rows = zip(rows, labels).map { row, label in
            Row(screenRows: row.screenRows, ordinal: row.ordinal, number: row.number, label: label, isFocused: row.isFocused)
        }
        self.focus = focus
        self.hiddenAbove = hiddenAbove
        self.hiddenBelow = hiddenBelow
    }

    private static func hasOption(numbered number: Int, in rows: ArraySlice<ScreenRow>) -> Bool {
        rows.contains { DialogRowScanner.numberedOption(in: $0, pointer: ">")?.number == number }
    }

    private static func scrollIndicator(_ text: String, arrow: Character) -> Int? {
        guard let first = text.first, first == arrow,
            let match = text.dropFirst().trimmingCharacters(in: .whitespaces).wholeMatch(of: /(\d+)\s+more/),
            let count = Int(match.1), count > 0
        else { return nil }
        return count
    }

    /// The labels Tab gives a command's rows, by the label each had.
    private static let amended = [
        "Yes, and tell Antigravity CLI what to do next": "Yes, run command",
        "No, and tell Antigravity CLI what to do differently": "No, cancel",
    ]
}
