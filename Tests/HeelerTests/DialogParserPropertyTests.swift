import Foundation
import Testing

@testable import Heeler

@Suite("Dialog parser properties")
struct DialogParserPropertyTests {
    // MARK: Synthesized dialogs

    /// What an Antigravity CLI command dialog asks. `render` draws it the way
    /// one look at the terminal might show it.
    private struct AgyCommandPrompt {
        var command: [String]
        var rule: [String]

        init(_ rng: inout SeededSplitMix64) {
            command = (0..<rng.nextInt(in: 1...14)).map { _ in rng.pick(from: PropertyAlphabet.words) }
            rule = (0..<rng.nextInt(in: 1...8)).map { _ in rng.pick(from: PropertyAlphabet.words) }
        }

        func render(_ rng: inout SeededSplitMix64, width narrowed: ClosedRange<Int> = 40...120) -> ANSIScreen {
            let width = rng.nextInt(in: narrowed)
            let ink = rng.nextBool() ? SGR.fg(rng.nextInt(in: 1...255), 200, 90) : ""
            let focused = rng.nextInt(in: 1...3)
            let hasNoteField = focused != 2 && rng.nextBool(probability: 0.3)
            var labels = ["Yes, run command", "Yes, and always allow " + rule.joined(separator: " "), "No, cancel"]
            if hasNoteField {
                labels[focused - 1] =
                    focused == 1
                    ? "Yes, and tell Antigravity CLI what to do next"
                    : "No, and tell Antigravity CLI what to do differently"
            }

            var rows = (0..<rng.nextInt(in: 0...6)).map { _ in rng.words(0...4) }
            rows += ["\(SGR.bold)\(ink)Command\(SGR.reset)", ink + String(repeating: "─", count: width) + SGR.reset]
            rows += ["Requesting permission for:", ""]
            rows += wrap(command.joined(separator: " "), width: width - 3).map { "   " + $0 }
            rows += ["", "\(SGR.bold)Run this command?\(SGR.reset)"]
            for (index, label) in labels.enumerated() {
                let isFocused = index + 1 == focused
                rows += wrap("\(index + 1). \(label)", width: width - 2).enumerated().map { line, text in
                    line > 0 ? text : (isFocused ? "> " : "  ") + text
                }
                if isFocused, hasNoteField { rows.append("    > " + rng.words(0...2)) }
            }
            rows.append(hasNoteField ? "enter Submit" : "↑/↓ Navigate" + rng.pick(from: ["", " · tab Amend"]))
            rows.append(rng.pick(from: ["", "model-\(rng.nextInt(in: 1...9))"]))
            return ScreenFixture.synthetic(rows)
        }
    }

    /// What an Oh My Pi tool approval asks.
    private struct OMPApproval {
        var tool: String
        var command: String
        var session: String

        init(_ rng: inout SeededSplitMix64) {
            tool = rng.pick(from: PropertyAlphabet.words)
            command = rng.words(1...5)
            session = rng.words(1...2)
        }

        func render(_ rng: inout SeededSplitMix64) -> ANSIScreen {
            let hasDraft = rng.nextBool(probability: 0.3)
            let focused = hasDraft ? 2 : rng.nextInt(in: 0...2)
            let pointer = rng.pick(from: ["❯", "›", ">", "\u{F054}"])
            let choices = ["Approve", "Approve \(session) for this session", hasDraft ? "Deny and send message" : "Deny"]
            let details = ["Command: \(command)", ""]
                + choices.enumerated().map { ($0 == focused ? "\(pointer) " : "  ") + $1 }
            let footer = "ctrl+q approve · esc deny · " + (hasDraft ? "deny and send" : "type to steer instead")
            let title = "Allow tool: \(tool)" + (rng.nextBool() ? " (\(rng.nextInt(in: 1...60))s)" : "")

            let width = rng.nextInt(in: 64...110)
            func boxed(_ text: String) -> String {
                let ink = rng.pick(from: ["", SGR.dim, SGR.bold])
                return "│ \(ink)\(text)\(SGR.reset)" + String(repeating: " ", count: width - text.count) + " │"
            }
            var rows = [rng.words(0...3), "╭─ \(title) " + String(repeating: "─", count: width - title.count - 1) + "╮"]
            rows += details.map(boxed)
            rows += ["├" + String(repeating: "─", count: width + 2) + "┤", boxed(footer)]
            rows.append("╰" + String(repeating: "─", count: width + 2) + "╯")
            return ScreenFixture.synthetic(rows)
        }
    }

    /// Cells on screen: an East Asian character takes two.
    private static func columns(_ text: some StringProtocol) -> Int {
        text.unicodeScalars.reduce(0) { $0 + ($1.value >= 0x2E80 ? 2 : 1) }
    }

    private static func wrap(_ text: String, width: Int) -> [String] {
        text.split(separator: " ").reduce(into: [""]) { rows, word in
            let row = rows[rows.count - 1]
            if row.isEmpty {
                rows[rows.count - 1] = String(word)
            } else if columns(row) + 1 + columns(word) <= width {
                rows[rows.count - 1] = row + " " + word
            } else {
                rows.append(String(word))
            }
        }
    }

    // MARK: Fuzzed screens

    private static let landmarks = [
        "\(SGR.bold)Command\(SGR.reset)", "\(SGR.bold)Question\(SGR.reset)", "\(SGR.bold)Pending edit\(SGR.reset)",
        "Accessing workspace:", "Requesting permission for:", "Run this command?", "Question 1/2: alpha?",
        "> 1. Yes, run command", "  2. No, cancel", "> 1. [x] alpha", "  2. [ ] bravo", "  3. Write-in...",
        "    > draft", "Your answer:", "↑/↓ Navigate · esc Cancel", "enter Submit", "f full diff",
        "╭─ Allow tool: bash ─╮", "╭─ Ask ─╮", "╭─ Review answers ─╮", "│ Command: alpha │", "│ ❯ Approve │",
        "│   Deny │", "│ ctrl+q approve · esc deny │", "│ ☐ alpha │", "│ ☑ bravo │", "│ ↑/↓ navigate  ⏎ select │",
        "├──────┤", "╰──────╯", "╰─ ", "Do you want to proceed?", "❯ 1. Yes", "  2. No, and tell Claude",
        "Would you like to run the following command?", "› 1. Yes, proceed (y)", "Press enter to confirm or esc to cancel",
        "> ", "❯ ", "› ", "! ls",
    ]

    private static func fuzzedRow(_ rng: inout SeededSplitMix64, width: Int) -> String {
        switch rng.nextInt(in: 0...9) {
        case 0: ""
        case 1: rng.pick(from: PropertyAlphabet.sgr) + String(repeating: rng.pick(from: ["─", "━", "╌"]), count: width)
        case 2...6: rng.pick(from: landmarks)
        default: rng.string(from: PropertyAlphabet.terminal, count: 0...width)
        }
    }

    private static func fuzzedScreen(_ rng: inout SeededSplitMix64) -> ANSIScreen {
        let width = rng.nextInt(in: 1...120)
        let height = rng.nextInt(in: 0...60)
        guard height > 0 else { return ANSIScreen(rows: []) }
        let rows = (0..<height).map { _ in fuzzedRow(&rng, width: width) }
        let screen = ScreenFixture.synthetic(rows)
        guard rng.nextBool() else { return screen }
        return ANSIScreen(
            rows: screen.rows, reportedColumns: width,
            cursor: ScreenCursor(row: rng.nextInt(in: 0...(height + 2)), column: rng.nextInt(in: 0...(width + 2)), visible: true))
    }

    /// A real dialog. Each tear loses, repeats or swaps a row, as a read
    /// during a redraw can.
    private static func dialogScreen(
        _ program: ChatProgram, tears: Int, _ rng: inout SeededSplitMix64
    ) -> ANSIScreen {
        let whole = program == .agy ? AgyCommandPrompt(&rng).render(&rng) : OMPApproval(&rng).render(&rng)
        var runs = whole.rows.map(\.runs)
        for _ in 0..<tears where runs.count > 1 {
            let index = rng.nextInt(in: 0...(runs.count - 1))
            switch rng.nextInt(in: 0...2) {
            case 0: runs.remove(at: index)
            case 1: runs.insert(runs[index], at: index)
            default: runs.swapAt(index, rng.nextInt(in: 0...(runs.count - 1)))
            }
        }
        return ANSIScreen(rows: runs.enumerated().map { ScreenRow(index: $0, runs: $1) })
    }

    // MARK: Parsing

    private static func actions(for dialog: BlockedDialog, _ rng: inout SeededSplitMix64) -> [DialogAction] {
        let text = rng.string(from: PropertyAlphabet.terminal + PropertyAlphabet.words, count: 0...4)
        let ordinals = Array(-1...(dialog.options.count + 2))
        return ordinals.flatMap { ordinal -> [DialogAction] in
            [
                .choose(ordinal: ordinal), .amend(ordinal: ordinal, note: text), .respond(ordinal: ordinal, text: text),
                .focus(ordinal: ordinal), .openNote(ordinal: ordinal), .submitSelection([ordinal], text: text),
            ]
        } + [
            .approvePlan(note: text), .submitSelection([]), .submitSelection(Set(ordinals)), .dismiss,
            .expandQuestions, .skipQuestion, .previousQuestion,
        ]
    }

    private static func requireSafePlans(
        for dialog: BlockedDialog, _ rng: inout SeededSplitMix64, _ run: PropertyRun
    ) throws {
        for action in actions(for: dialog, &rng) {
            guard let plan = try? DialogActionPlanner.plan(action, for: dialog, toolUseID: "call") else { continue }
            if case .choose(let ordinal) = action {
                try run.require(dialog.option(ordinal) != nil, "\(dialog.kind) chose a missing option \(ordinal)")
            }
            try run.require(!plan.steps.isEmpty, "\(dialog.kind) planned nothing for \(action)")
            for case .paste(let text) in plan.steps {
                try run.require(
                    !text.unicodeScalars.contains { $0 != "\n" && $0.properties.generalCategory == .control },
                    "\(dialog.kind) pastes a control character: \(text.debugDescription)")
            }
        }
    }

    private static func requireCoherent(
        _ dialog: BlockedDialog, on screen: ANSIScreen, program: ChatProgram, _ run: PropertyRun
    ) throws {
        try run.require(dialog.program == program, "\(program) parsed a \(dialog.kind)")
        try run.require(
            dialog.rows.lowerBound >= 0 && dialog.rows.upperBound <= screen.rows.count,
            "\(dialog.kind) covers \(dialog.rows) of \(screen.rows.count) rows")
        try run.require(
            dialog.options.map(\.ordinal) == Array(1..<(dialog.options.count + 1)),
            "\(dialog.kind) numbers its options \(dialog.options.map(\.ordinal))")
        if let focused = dialog.focus.focusedOrdinal {
            try run.require(dialog.option(focused) != nil, "\(dialog.kind) focuses a missing option \(focused)")
        }
    }

    @Test("Every program reads any screen, and a dialog on it holds sending", arguments: UInt64(1)...60)
    func anyScreenParsesAndDialogsHoldSending(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        var dialogs: Set<ChatProgram> = []
        for step in 1...12 {
            run.step = step
            let screen =
                step.isMultiple(of: 2)
                ? Self.fuzzedScreen(&rng)
                : Self.dialogScreen(
                    step % 4 == 1 ? .agy : .omp, tears: step < 4 ? 0 : rng.nextInt(in: 1...4), &rng)
            for program in ChatProgram.allCases {
                let state = InputBoxStateDetector.detect(screen, program: program)
                try run.require(
                    !(state.isSendable && state.allowsSendAnyway), "\(program) is both sendable and held: \(state)")
                let parsed = BlockedDialogParser.parse(screen, program: program)
                guard parsed != .none else { continue }
                dialogs.insert(program)
                guard case .dialog = state else {
                    try run.require(false, "\(program) shows a dialog but its input box reads \(state)")
                    return
                }
                try run.require(!state.isSendable && !state.allowsSendAnyway, "\(program) can send over a dialog")
                guard let dialog = parsed.dialog else { continue }
                try Self.requireCoherent(dialog, on: screen, program: program, run)
                try Self.requireSafePlans(for: dialog, &rng, run)
            }
        }
        try run.require(dialogs.isSuperset(of: [.agy, .omp]), "the generator reached dialogs only for \(dialogs)")
    }

    @Test("Send Anyway overrides only an overlay or an unknown box")
    func sendAnywayOverridesOnlyUncertainStates() {
        let overridable: [InputBoxState] = [.overlay("menu"), .unknown("layout")]
        let final: [InputBoxState] = [
            .empty(placeholder: nil), .empty(placeholder: "hint"), .text("draft"), .shellMode("ls"), .disabled("busy"),
            .dialog(title: nil), .dialog(title: "Plan"), .noComposer("home"),
        ]
        #expect(overridable.allSatisfy { $0.allowsSendAnyway && !$0.isSendable })
        #expect(final.allSatisfy { !$0.allowsSendAnyway })
    }

    // MARK: Fingerprints

    @Test("An agy command keeps its fingerprint across redraws and loses it with its content", arguments: UInt64(1)...80)
    func agyFingerprintFollowsContent(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        let run = PropertyRun(seed: seed)
        let prompt = AgyCommandPrompt(&rng)
        let first = try #require(AgyDialogParser.parse(prompt.render(&rng)).dialog, "seed=\(seed)")
        let redrawn = try #require(AgyDialogParser.parse(prompt.render(&rng)).dialog, "seed=\(seed)")
        try run.require(first.kind == .agyCommand, "parsed as \(first.kind)")
        try run.require(first.fingerprint == redrawn.fingerprint, "a redraw changed \(prompt)")

        var otherCommand = prompt
        otherCommand.command[rng.nextInt(in: 0...(prompt.command.count - 1))] = "zulu"
        var otherRule = prompt
        otherRule.rule[rng.nextInt(in: 0...(prompt.rule.count - 1))] = "zulu"
        for changed in [otherCommand, otherRule] {
            let dialog = try #require(AgyDialogParser.parse(changed.render(&rng)).dialog, "seed=\(seed)")
            try run.require(!dialog.fingerprint.matches(first.fingerprint), "\(changed) reads as \(prompt)")
        }
    }

    private static let wideWords = ["削除", "テスト", "構成", "日本語", "빌드", "漢字。"]

    @Test("A command in any script reads the same on a narrow terminal", arguments: UInt64(1)...60)
    func narrowTerminalsKeepWideCommands(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        let run = PropertyRun(seed: seed)
        var prompt = AgyCommandPrompt(&rng)
        prompt.command = (0..<rng.nextInt(in: 2...10)).map { _ in
            rng.pick(from: PropertyAlphabet.words + Self.wideWords)
        }
        let narrow = try #require(AgyDialogParser.parse(prompt.render(&rng, width: 30...44)).dialog, "seed=\(seed)")
        let wide = try #require(AgyDialogParser.parse(prompt.render(&rng, width: 90...120)).dialog, "seed=\(seed)")
        try run.require(narrow.fingerprint == wide.fingerprint, "width changed \(prompt)")
        for dialog in [narrow, wide] {
            try run.require(
                DialogRowScanner.comparable(dialog.subject.command ?? "")
                    == DialogRowScanner.comparable(prompt.command.joined(separator: " ")),
                "read \(dialog.subject.command ?? "nothing") for \(prompt.command)")
        }
    }

    // MARK: Answers

    private actor Pane {
        private var screen: ANSIScreen
        private(set) var keys: [[String]] = []

        init(_ screen: ANSIScreen) { self.screen = screen }

        func show(_ screen: ANSIScreen) { self.screen = screen }
        func read() -> ANSIScreen { screen }
        func send(_ keys: [String]) { self.keys.append(keys) }
    }

    @Test("A call in the conversation never answers another dialog on screen", arguments: UInt64(1)...60)
    @MainActor
    func aTapNeverReachesAnotherDialog(seed: UInt64) async throws {
        var rng = SeededSplitMix64(seed: seed)
        let run = PropertyRun(seed: seed)
        let prompt = AgyCommandPrompt(&rng)
        let pane = Pane(prompt.render(&rng))
        let store = BlockedCardStore(
            program: .agy,
            io: BlockedScreenIO(
                readScreen: { await pane.read() }, sendKeys: { await pane.send($0) },
                paste: { await pane.send([$0]) }),
            clock: ManualClock().clock)
        let call = ChatPendingRequest(
            entryID: ChatEntryID("call"), callID: "call", kind: .command, toolName: "run_command",
            summary: prompt.command.joined(separator: " "))
        store.update(transcript: ChatTranscript(entries: [], pendingRequests: [call]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let tapped) = store.content else {
            try run.require(false, "no card for \(prompt): \(store.content)")
            return
        }
        try run.require(tapped.request == call, "no call for \(prompt)")

        var other = prompt
        other.command[rng.nextInt(in: 0...(prompt.command.count - 1))] = "zulu"
        await pane.show(rng.nextBool(probability: 0.8) ? other.render(&rng) : Self.fuzzedScreen(&rng))
        if rng.nextBool() { await store.refresh() }
        let action: DialogAction = rng.pick(
            from: [.choose(ordinal: 1), .choose(ordinal: 2), .choose(ordinal: 3), .amend(ordinal: 1, note: "alpha"), .dismiss])
        await store.perform(action, shownCard: tapped)
        let keys = await pane.keys
        try run.require(keys.isEmpty, "\(action) on \(prompt) sent \(keys)")
        try run.require(store.progress == .ready, "left the card \(store.progress)")
    }

    private static func questions(
        for program: ChatProgram, _ rng: inout SeededSplitMix64
    ) -> [FakeQuestionTUI.Question] {
        (1...rng.nextInt(in: 2...4)).map { number in
            let labels = (1...rng.nextInt(in: 2...4)).map { "\(rng.pick(from: PropertyAlphabet.words + wideWords)) \($0)" }
            return FakeQuestionTUI.Question(
                header: "Tab\(number)", text: "\(rng.words(1...4)) \(rng.pick(from: wideWords)) \(number)?",
                options: labels, isMultiSelect: program == .claude && rng.nextBool())
        }
    }

    private static func filled(_ draft: QuestionFormDraft, _ rng: inout SeededSplitMix64) -> QuestionFormDraft {
        var draft = draft
        for (index, question) in draft.form.questions.enumerated() {
            draft.go(to: index)
            let option = rng.nextInt(in: 0...(question.options.count - 1))
            if question.isMultiSelect {
                for other in question.options.indices where other == option || rng.nextBool(probability: 0.3) {
                    draft.toggle(other)
                }
            } else if rng.nextBool(probability: 0.3) {
                draft.type(rng.words(1...3))
            } else {
                draft.choose(option)
            }
        }
        return draft
    }

    /// The drawn program is the model: whatever page it shows something else
    /// on, it gets no answer past that page, and the same answers finish it.
    @Test("A form gives its answers whole, also after stopping on any page", arguments: UInt64(1)...60)
    @MainActor
    func formsAnswerWhatWasFilledIn(seed: UInt64) async throws {
        var rng = SeededSplitMix64(seed: seed)
        let run = PropertyRun(seed: seed)
        let program = rng.pick(from: [ChatProgram.claude, .codex])
        let questions = Self.questions(for: program, &rng)
        let tui = FakeQuestionTUI(program, questions)
        let store = BlockedCardStore(
            program: program,
            io: BlockedScreenIO(
                readScreen: { await tui.read() }, sendKeys: { await tui.send($0) }, paste: { await tui.paste($0) }),
            clock: ManualClock().clock)
        let call = ChatPendingRequest(
            entryID: ChatEntryID("ask"), callID: "ask", kind: .question,
            toolName: program == .claude ? "AskUserQuestion" : "request_user_input", summary: "",
            questions: questions.map { question in
                ChatQuestion(
                    header: question.header, text: question.text, options: question.options.map { .init(label: $0) },
                    isMultiSelect: question.isMultiSelect)
            })
        store.update(transcript: ChatTranscript(entries: [], pendingRequests: [call]))
        store.update(activity: .blocked)
        await store.refresh()
        func form() throws -> (card: BlockedCard, draft: QuestionFormDraft) {
            guard case .card(let card) = store.content, let draft = store.formDraft(for: card) else {
                try run.require(false, "no form for \(questions): \(store.content)")
                throw CancellationError()
            }
            return (card, draft)
        }

        var (card, draft) = try form()
        draft = Self.filled(draft, &rng)
        if rng.nextBool() {
            let page = rng.nextInt(in: 0...(questions.count - 1))
            await tui.draw(question: page, as: "Something else?")
            await store.submit(draft, shownCard: card)
            let given = await tui.answers
            try run.require(given[page...].allSatisfy { $0 == nil }, "answered past page \(page): \(given)")
            try run.require(given[..<page].allSatisfy { $0 != nil }, "stopped before page \(page): \(given)")
            await tui.draw(question: page, as: questions[page].text)
            await store.refresh()
            let resumed = try form()
            try run.require(resumed.draft.answers == draft.answers, "lost answers on page \(page)")
            try run.require(resumed.draft.firstPage == page, "resumes on \(resumed.draft.firstPage), not \(page)")
            (card, draft) = resumed
        }
        await store.submit(draft, shownCard: card)

        let state = await tui.state
        try run.require(state == .submitted, "\(program) reads \(state): \(store.notice ?? "")")
        let answers = try #require(draft.answers)
        let expected = zip(answers, draft.form.questions).map { answer, question in
            let text = draft.form.text(of: answer, for: question)
            if program == .codex, case .text = answer { return "None of the above: \(text)" }
            return text
        }
        let given = await tui.answers.compactMap(\.self)
        try run.require(given == expected, "gave \(given) for \(expected)")
    }

    @Test("An Oh My Pi approval keeps its fingerprint across redraws and loses it with its content", arguments: UInt64(1)...80)
    func ompFingerprintFollowsContent(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        let run = PropertyRun(seed: seed)
        let approval = OMPApproval(&rng)
        let first = try #require(OMPDialogParser.parse(approval.render(&rng)).dialog, "seed=\(seed)")
        let redrawn = try #require(OMPDialogParser.parse(approval.render(&rng)).dialog, "seed=\(seed)")
        try run.require(first.kind == .ompApproval && first.options.count == 3, "parsed as \(first.kind)")
        try run.require(first.fingerprint == redrawn.fingerprint, "a redraw changed \(approval)")

        var others = [approval, approval, approval]
        others[0].command += " zulu"
        others[1].session += " zulu"
        others[2].tool += "zulu"
        for changed in others {
            let dialog = try #require(OMPDialogParser.parse(changed.render(&rng)).dialog, "seed=\(seed)")
            try run.require(!dialog.fingerprint.matches(first.fingerprint), "\(changed) reads as \(approval)")
        }
    }

    @Test("An excerpt's fingerprint ignores spacing and the pointer only", arguments: UInt64(1)...80)
    func excerptFingerprintIgnoresPointer(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        let run = PropertyRun(seed: seed)
        let rows = (0..<rng.nextInt(in: 1...12)).map { _ in rng.words(1...5) }
        let plain = DialogFingerprint(program: .claude, excerptRows: rows)
        let pointed = rows.map { row in
            rng.pick(from: ["", "❯ ", "  › "]) + row.replacing(" ", with: rng.pick(from: [" ", "   "])) + "  "
        }
        try run.require(DialogFingerprint(program: .claude, excerptRows: pointed) == plain, "pointer changed \(rows)")

        var changed = rows
        changed[rng.nextInt(in: 0...(rows.count - 1))] += " zulu"
        try run.require(DialogFingerprint(program: .claude, excerptRows: changed) != plain, "missed a change to \(rows)")
        try run.require(DialogFingerprint(program: .codex, excerptRows: rows) != plain, "programs share a fingerprint")
        try run.require(
            DialogFingerprint(program: .claude, excerptRows: [rows.joined()] + [""]) != plain, "row breaks are lost")
    }

    @Test("Partial reads match symmetrically and merge once", arguments: UInt64(1)...150)
    func fingerprintAlgebra(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        let run = PropertyRun(seed: seed)
        struct Read {
            let title: String
            let request: String?
            let rule: String?
            let fingerprint: DialogFingerprint
        }
        func read() -> Read {
            let title = rng.pick(from: ["alpha", "bravo"])
            let request = rng.pick(from: [nil, "$ ls", "$ pwd"])
            let rule = rng.pick(from: [nil, "- ls *", "- pwd *"])
            return Read(
                title: title, request: request, rule: rule,
                fingerprint: DialogFingerprint(
                    program: .opencode, kind: .openCodePermission, title: title, sourceSuffix: nil, body: [],
                    progress: nil, options: [], requestLines: request.map { [$0] }, ruleLines: rule.map { [$0] }))
        }
        let (one, other) = (read(), read())
        let conflicts =
            one.title != other.title || Set([one.request, other.request].compactMap(\.self)).count > 1
            || Set([one.rule, other.rule].compactMap(\.self)).count > 1
        let (a, b) = (one.fingerprint, other.fingerprint)
        try run.require(a.matches(a), "\(one) does not match itself")
        try run.require(a.matches(b) == !conflicts, "\(one) against \(other)")
        try run.require(b.matches(a) == a.matches(b), "\(one) and \(other) disagree on matching")
        try run.require(a.merging(a) == a, "\(one) changed by merging itself")
        let merged = a.merging(b)
        try run.require(merged.merging(b) == merged, "merging \(other) twice differs from once")
        guard !conflicts else { return }
        try run.require(merged == b.merging(a), "merging depends on the order of \(one) and \(other)")
        try run.require(merged.matches(a) && merged.matches(b), "\(one) with \(other) matches neither")
    }

    // MARK: Planner text and digits

    @Test("Field text is one clean line, taken whole or refused", arguments: UInt64(1)...150)
    func fieldTextIsClean(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        for step in 1...20 {
            run.step = step
            let text = rng.string(from: PropertyAlphabet.unicode + ["漢", "x", "\n", "\r\n", "\u{2028}"], count: 0...8)
            let unsafe = text + rng.pick(from: PropertyAlphabet.controls) + "x"
            #expect(throws: DialogPlanError.unsafeText, "seed=\(seed) step=\(step)") {
                try DialogActionPlanner.multilineFieldText(unsafe)
            }
            let breaks: Set<Unicode.Scalar> = ["\n", "\r", "\u{2028}", "\u{2029}"]
            let isMultiline = text.unicodeScalars.contains(where: breaks.contains)
            let line = try? DialogActionPlanner.fieldText(text)
            try run.require(!(isMultiline && line != nil), "took a line break in \(text.debugDescription)")
            try run.require((try? DialogActionPlanner.fieldText(unsafe)) == nil, "took \(unsafe.debugDescription)")

            for (kept, isLine) in [(line, true), (try? DialogActionPlanner.multilineFieldText(text), false)] {
                guard let kept else {
                    let isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    try run.require(isBlank || (isLine && isMultiline), "refused \(text.debugDescription)")
                    continue
                }
                let again = isLine ? try DialogActionPlanner.fieldText(kept) : try DialogActionPlanner.multilineFieldText(kept)
                try run.require(again == kept, "a second pass changed \(kept.debugDescription)")
                try run.require(
                    !kept.isEmpty && kept == kept.trimmingCharacters(in: .whitespaces), "untrimmed \(kept.debugDescription)")
            }
        }
    }

    @Test("Only 1 through 9 have a digit key")
    func digitKeysCoverOneThroughNine() {
        let keys = (-20...120).compactMap { DialogActionPlanner.digitKey($0) }
        #expect(keys == ["1", "2", "3", "4", "5", "6", "7", "8", "9"])
        #expect(DialogActionPlanner.digitKey(nil) == nil)
    }

    private static func isUnsupported(_ number: Int, _ excerpt: GenericDialogExcerpt, _ program: ChatProgram) -> Bool {
        do {
            _ = try DialogActionPlanner.plan(number: number, for: excerpt, program: program)
            return false
        } catch {
            if case .unsupported = error { return true }
            return false
        }
    }

    @Test("A digit is never pressed while a text field has the cursor", arguments: UInt64(1)...80)
    func digitsStayOutOfTextFields(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        let run = PropertyRun(seed: seed)
        let count = rng.nextInt(in: 1...9)
        let options = (1...count).map { "  \($0). " + rng.words(1...3) }
        let number = rng.nextInt(in: 1...count)
        func excerpt(adding row: String?) -> GenericDialogExcerpt {
            var rows = options
            if let row { rows.insert(row, at: rng.nextInt(in: 0...count)) }
            return GenericDialogExcerpt(
                rows: ScreenFixture.synthetic(rows).rows,
                numbered: Dictionary(uniqueKeysWithValues: options.enumerated().map { ($0 + 1, $1) }), reason: "test",
                fingerprint: DialogFingerprint(program: .claude, excerptRows: rows))
        }

        for program in [ChatProgram.claude, .codex, .agy] {
            let plan = try DialogActionPlanner.plan(number: number, for: excerpt(adding: nil), program: program)
            try run.require(plan.steps == [.keys(["\(number)"])], "\(program) sends \(plan.steps) for \(number)")
        }
        let cursor = excerpt(adding: "alpha\(SGR.reverse) \(SGR.reset)")
        try run.require(Self.isUnsupported(number, cursor, .claude), "Claude's cursor takes the digit \(number)")
        for field in ["Your answer:", "    > " + rng.words(0...2)] {
            try run.require(
                Self.isUnsupported(number, excerpt(adding: field), .agy), "agy's field \(field) takes the digit \(number)")
        }
    }
}
