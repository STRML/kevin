import Foundation

enum TerminalDialogAnswer {
    struct Plan {
        var steps: [DialogStep]
        var focusesInput = false
    }

    static func plan(_ choice: TerminalDialogChoice, on dialog: BlockedDialog) throws(DialogPlanError) -> Plan {
        guard !dialog.answersHeld, !dialog.focus.keysMissOptions else { throw .composerDraft }
        switch choice {
        case .option(let n):
            guard let option = dialog.option(n) else { throw .noSuchOption(n) }
            if option.role == .otherText { return try focusField(option, on: dialog) }
            if option.role == .answer, dialog.isMultiSelect { return try toggle(option, on: dialog) }
            let plan = try DialogActionPlanner.plan(.choose(ordinal: n), for: dialog)
            return Plan(steps: plan.steps, focusesInput: plan.focusesComposer || option.role == .chat)
        case .notes:
            guard dialog.subject.showsPreviews, dialog.focus.focusedOrdinal.flatMap(dialog.option)?.role == .answer
            else { throw .noFocus }
            return Plan(steps: dialog.focus.notesText == nil ? [.keys(["n"])] : [], focusesInput: true)
        case .tab(let name):
            let tabs = dialog.subject.questionHeaders + ["Submit"]
            let active = dialog.kind == .claudeQuestionReview ? "Submit" : dialog.progress
            guard dialog.program == .claude, !dialog.hasTypedText, dialog.focus.notesText == nil,
                  Set(tabs).count == tabs.count, let active, let from = tabs.firstIndex(of: active),
                  let to = tabs.firstIndex(of: name), from != to else { throw .noFocus }
            var steps: [DialogStep] = []
            let delta = to > from ? 1 : -1
            for i in stride(from: from + delta, through: to, by: delta) {
                steps += [.keys([delta == 1 ? "right" : "left"]),
                          .expect(.page(tabs[i] == "Submit" ? ClaudeDialogParser.reviewPage : tabs[i]))]
            }
            return Plan(steps: steps)
        }
    }

    private static func focusField(_ option: DialogOption, on dialog: BlockedDialog) throws(DialogPlanError) -> Plan {
        guard !dialog.hasTypedText else { throw .textFieldNotEmpty }
        var builder = StepBuilder(dialog: dialog)
        switch dialog.kind {
        case .claudeQuestion, .claudePlan:
            guard option.input != nil, dialog.focus.notesText == nil else { throw .needsText }
            if dialog.isMultiSelect { try builder.move(to: option.ordinal) }
            else { try builder.focusField(option) }
        case .codexQuestion:
            if dialog.focus.notesText == nil {
                try builder.move(to: option.ordinal)
                builder.keys("tab")
                builder.expect(.notes(""))
            } else if dialog.focus.focusedOrdinal != option.ordinal { throw .noFocus }
        case .agyQuestion:
            guard let digit = DialogActionPlanner.digitKey(option.number) else { throw .noFocus }
            if dialog.focus.feedbackOrdinal == nil {
                builder.keys(digit)
                builder.expect(.feedbackMode(ordinal: option.ordinal))
            } else if dialog.focus.feedbackOrdinal != option.ordinal { throw .noFocus }
        case .ompQuestion where option.input != nil:
            try builder.move(to: option.ordinal)
        default: throw .needsText
        }
        return Plan(steps: builder.steps, focusesInput: true)
    }

    private static func toggle(_ option: DialogOption, on dialog: BlockedDialog) throws(DialogPlanError) -> Plan {
        guard !dialog.hasTypedText, dialog.focus.feedbackOrdinal == nil,
              dialog.focus.notesText == nil, option.isChecked != nil else { throw .textFieldNotEmpty }
        var builder = StepBuilder(dialog: dialog)
        switch dialog.program {
        case .claude, .agy:
            guard let digit = DialogActionPlanner.digitKey(option.number) else { throw .noFocus }
            if dialog.program == .claude { try builder.leaveField() }
            builder.keys(digit)
        case .omp:
            try builder.move(to: option.ordinal)
            builder.keys("space")
        default: throw .noFocus
        }
        builder.expect(.checked(dialog.focus.checked.symmetricDifference([option.ordinal])))
        return Plan(steps: builder.steps)
    }

    /// Types the choice's keys one checked step at a time. `fenced` asks for the Host's acknowledgment of
    /// each key and returns the last one's position: a key the Host did not acknowledge throws
    /// `CmuxFailure.deliveryUnknown`, a write that may be unsettled is settled before the first key, and
    /// a connection with no acknowledged lane types nothing.
    @MainActor @discardableResult
    static func send(_ choice: TerminalDialogChoice, on shown: BlockedDialog, io: BlockedScreenIO, fenced: Bool = false,
                     deliveryMayHaveStarted: @MainActor (Bool) -> Void = { _ in },
                     current: @escaping @MainActor @Sendable () -> Bool) async throws -> CmuxAnswerFence? {
        let changed = HerdrCoreChatTyping.Refusal(message: BlockedCardStore.changedMessage)
        let fence = fenced ? io.writeAnswer : nil
        guard current(), fenced ? fence != nil : io.typeWhileShowing != nil else { throw changed }
        if fence != nil { try await io.prepareAnswerRetry?() }
        let first = try await io.readScreen()
        guard let parsed = BlockedDialogParser.parse(first, program: shown.program).dialog,
              parsed == shown, current() else { throw changed }
        let plan = try Self.plan(choice, on: shown)
        var expected = shown
        var sentEarlierKey = false
        var acknowledged: CmuxAnswerFence?
        for step in plan.steps {
            try Task.checkCancellation()
            guard current() else { throw changed }
            switch step {
            case .keys(let keys):
                // Each planner step has its own fresh read, including Enter after navigation.
                guard keys.count == 1 else { throw changed }
                let prior = expected
                deliveryMayHaveStarted(true)
                let stillShown: @Sendable (ANSIScreen) async -> Bool = { screen in
                    guard BlockedDialogParser.parse(screen, program: prior.program).dialog == prior else { return false }
                    return await current()
                }
                do {
                    if let fence {
                        acknowledged = try await fence(.keys(keys), stillShown, nil)
                    } else if let write = io.typeWhileShowing {
                        try await write(.keys(keys), stillShown)
                    }
                    sentEarlierKey = true
                } catch {
                    if error is HerdrCoreChatTyping.Refusal || error is TerminalAttachInputError {
                        deliveryMayHaveStarted(sentEarlierKey)
                    }
                    throw error
                }
            case .paste: throw changed
            case .expect(let expectation):
                let deadline = ContinuousClock.now + .seconds(2)
                while true {
                    let screen = try await io.readScreen()
                    guard current() else { throw changed }
                    let seen = DialogObservation(screen: screen, program: shown.program)
                    if let next = seen.result.dialog,
                       expectation.isMet(by: seen, fingerprint: expected.fingerprint),
                       consistent(next, after: expected, expecting: expectation) {
                        expected = next
                        break
                    }
                    guard seen.result.dialog == expected, ContinuousClock.now < deadline else { throw changed }
                    try await Task.sleep(for: .milliseconds(70))
                }
            }
        }
        return acknowledged
    }

    private static func consistent(_ next: BlockedDialog, after prior: BlockedDialog,
                                   expecting change: DialogExpectation) -> Bool {
        if case .page = change {
            return next.program == prior.program && next.subject.questionHeaders == prior.subject.questionHeaders
        }
        guard next.fingerprint.matches(prior.fingerprint),
              next.options.map(\.label) == prior.options.map(\.label),
              next.options.map(\.detail) == prior.options.map(\.detail) else { return false }
        var focus = prior.focus
        switch change {
        case .focus(let n): focus.focusedOrdinal = n
        case .checked(let checked):
            focus.checked = checked
            // agy's digit also moves the pointer to the toggled answer.
            if prior.program == .agy { focus.focusedOrdinal = prior.focus.checked.symmetricDifference(checked).first }
        case .feedbackMode(let n):
            focus.focusedOrdinal = n
            focus.feedbackOrdinal = n
        case .notes(let text): focus.notesText = text
        case .notesClosed: focus.notesText = nil
        case .dropdownClosed: focus.dropdownOpen = false
        default: return false
        }
        return next.focus == focus
    }
}
