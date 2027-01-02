import Foundation

struct CmuxChatHolder: Equatable, Sendable {
    let surfaceID: String
    let connectionID: UUID
    let pid: Int
    let program: ChatProgram
    let start: String
}

struct CmuxChatSnapshot: Sendable {
    let holder: CmuxChatHolder
    let screen: ANSIScreen
    let bracketedPaste: Bool
    let blocked: Bool
    /// What Terminal views had typed into the pane when this was read.
    var localWrites = 0
    /// False where the rows may be scrolled back from what the program shows.
    let showsLiveRows: Bool
    let foreground: CmuxChatForeground
}

/// A pane's foreground process and Agent as the Host last listed them. The
/// process a Chat is bound to can be a child of this one.
struct CmuxChatForeground: Equatable, Sendable {
    let pid: Int
    let kind: String
}

/// The pane as a checked write is about to leave for it.
struct CmuxChatSight: Sendable {
    let screen: ANSIScreen
    let bracketedPaste: Bool
    let foreground: CmuxChatForeground?
}

/// Throws, so that nothing is sent, once the pane has moved on from what was read.
typealias CmuxChatCheck = @MainActor @Sendable (CmuxChatSight) throws -> Void

enum CmuxChatDelivery: Equatable, Sendable {
    case sent
    case acknowledged(CmuxAnswerFence)
    /// cmux holds the input until the terminal can take it.
    case queued
}

/// A size-less lease on one surface and connection. Only a write known never to
/// have left may throw TerminalAttachInputError or a Refusal. Settle awaits a host-loop FIFO
/// acknowledgement behind previous writes, even when another viewer kept the attach open.
struct CmuxChatAttach: Sendable {
    let read: @MainActor @Sendable () async throws -> CmuxChatSnapshot
    let write: @MainActor @Sendable (BlockedScreenIO.Typing) async throws -> CmuxChatDelivery
    /// As `write`, for input that rests on a snapshot. Nothing is sent, and it
    /// throws, once a Terminal view has typed since the snapshot that counted
    /// this many `localWrites` (`CmuxChatTyping.TypedElsewhere`), or the check
    /// throws as the input leaves.
    let writeUnlessTyped: @MainActor @Sendable (
        BlockedScreenIO.Typing, Int, @escaping CmuxChatCheck) async throws -> CmuxChatDelivery
    let settle: @MainActor @Sendable () async throws -> Void
    let close: @MainActor @Sendable () async -> Void
}

@MainActor
final class CmuxChatTyping: CheckedChatTyping, CheckedComposerSend {
    private typealias Refusal = HerdrCoreChatTyping.Refusal
    struct TypedElsewhere: Error, Equatable {}
    struct ScreenChanged: Error, Equatable {}
    private typealias Basis = (localWrites: Int, check: CmuxChatCheck)
    private typealias ScreenTest = @MainActor @Sendable (ANSIScreen) -> Bool
    private let open: @MainActor () async throws -> CmuxChatAttach
    /// Lives with the pane, including while a reconnect replaces its typing lease.
    @MainActor final class InputState {
        fileprivate let dialogProbePace = ClaudeDialogProbePace()
        fileprivate var writing = false
        fileprivate var needsSettlement = false
        fileprivate var withheld: Withheld?
    }

    /// A paste of this Send's own that is in the box and has had no Enter,
    /// with the pane as it was when it went in.
    /// What proves the box holds the paste: the box the paste should leave,
    /// derived from the paste, until a read has validated it, and from then
    /// on the very rows that read showed, chip numbers included.
    fileprivate enum Proof: Equatable {
        case expected(ClaudeBoxDraft.Expectation)
        case rows([String])
    }

    fileprivate struct Withheld: Equatable {
        let id = UUID()
        let holder: CmuxChatHolder
        let foreground: CmuxChatForeground
        let localWrites: Int
        /// What the box must show for Enter alone to send the draft.
        var proof: Proof
    }

    private let state: InputState
    private let clock: BlockedCardClock
    private var screenHolder: CmuxChatHolder?
    private var holderChangedAtRead = false
    private var inputHolder: CmuxChatHolder? { holderChangedAtRead ? nil : screenHolder }

    init(state: InputState = InputState(), clock: BlockedCardClock = .live,
         open: @escaping @MainActor () async throws -> CmuxChatAttach) {
        self.state = state
        self.clock = clock
        self.open = open
    }

    var blockedScreen: BlockedScreenIO {
        var io = BlockedScreenIO.unavailable
        io.readOpensAttach = true
        io.checksVisibleClaudeDialogs = true
        io.dialogProbePace = state.dialogProbePace
        io.holdsDialogsWhileUnknown = true
        io.checksTrustWithStaleWorkingReport = true
        io.readScreen = { try await self.readScreen() }
        io.typeWhileShowing = { input, check in try await self.type(input, whileShowing: check) }
        io.writeAnswer = { input, check, atWrite in
            let delivery = try await self.type(input, whileShowing: check, atWrite: atWrite)
            guard case .acknowledged(let fence) = delivery else { throw CmuxFailure.deliveryUnknown }
            return fence
        }
        io.prepareAnswerRetry = { try await self.prepareAnswerRetry() }
        io.sendHeadsUpDigit = { digit, stamp, authorized in
            try await self.sendHeadsUpDigit(digit, from: stamp, whileShowing: authorized)
        }
        return io
    }

    func prepareAnswerRetry() async throws {
        if state.needsSettlement { try await withInput(acceptSettlement: true) { _ in } }
    }

    private func withAttach<T>(_ body: @MainActor (CmuxChatAttach) async throws -> T) async throws -> T {
        let attach = try await open()
        do {
            let result = try await body(attach)
            await attach.close()
            return result
        } catch {
            await attach.close()
            throw error
        }
    }

    private func withInput<T>(acceptSettlement: Bool = false, _ body: @MainActor (CmuxChatAttach) async throws -> T) async throws -> T {
        guard !state.writing else { throw Refusal(message: Self.busy) }
        state.writing = true
        defer { state.writing = false }
        return try await withAttach { lease in
            if state.needsSettlement {
                try await lease.settle()
                _ = try await lease.read()
                state.needsSettlement = false
                if !acceptSettlement { throw Refusal(message: Self.checkLastInput) }
            }
            return try await body(lease)
        }
    }

    @discardableResult
    private func write(_ input: BlockedScreenIO.Typing, on lease: CmuxChatAttach,
                       restingOn basis: Basis?) async throws -> CmuxChatDelivery {
        do {
            let delivery: CmuxChatDelivery
            if let basis {
                delivery = try await lease.writeUnlessTyped(input, basis.localWrites, basis.check)
            } else {
                delivery = try await lease.write(input)
            }
            // A queued paste or literal `!` shows on no screen yet, so the next input waits until the user has looked.
            if delivery == .queued {
                switch input {
                case .paste, .text:
                    state.needsSettlement = true
                case .keys:
                    break
                }
            }
            return delivery
        } catch {
            if !(error is TerminalAttachInputError || error is Refusal
                || error is TypedElsewhere || error is ScreenChanged) {
                state.needsSettlement = true
            }
            throw error
        }
    }

    func readScreen() async throws -> ANSIScreen {
        let sample = try await withAttach { try await $0.read() }
        holderChangedAtRead = screenHolder != nil && sample.holder != screenHolder
        screenHolder = sample.holder
        return sample.screen
    }

    func paste(_ text: String) async throws { try await type(.paste(text)) }

    /// Pastes `text`, a staged image's path, into the program's input box and
    /// presses nothing: only where the box is on the live screen, empty or
    /// holding a draft, and no dialog is open. Claude Code makes a chip of a
    /// path pasted alone.
    /// `holds` says whether the Agent the path was added to is still the one
    /// in the pane, and is asked before the read, after it and in the write's
    /// own turn.
    func pasteIntoInput(_ text: String, holds: (@MainActor @Sendable () -> Bool)? = nil) async throws {
        guard holds?() ?? true else { throw Refusal(message: Self.agentChanged) }
        _ = try await readScreen()
        guard holds?() ?? true else { throw Refusal(message: Self.agentChanged) }
        guard let program = screenHolder?.program else { throw Refusal(message: Self.notLive) }
        try await type(.paste(text), whileShowing: { screen in
            switch InputBoxStateDetector.detect(screen, program: program) {
            case .empty, .text: true
            default: false
            }
        }, holds: holds)
    }
    func press(_ keys: [String]) async throws { try await type(.keys(keys)) }

    func sendHeadsUpDigit(_ digit: String, from stamp: CmuxDialogRead,
                          whileShowing authorized: @escaping @MainActor @Sendable (ANSIScreen) -> Bool) async throws {
        try await type(.keys([digit]), whileShowing: { screen in
            guard screen.cmuxDialogRead == stamp else { return false }
            return await authorized(screen)
        }, atWrite: authorized)
    }

    @discardableResult
    private func type(
        _ input: BlockedScreenIO.Typing,
        whileShowing check: (@Sendable (ANSIScreen) async -> Bool)? = nil,
        holds: (@MainActor @Sendable () -> Bool)? = nil,
        atWrite: ScreenTest? = nil
    ) async throws -> CmuxChatDelivery {
        let expected = inputHolder
        let needsMultilinePasteCheck: Bool = if case .paste(let text) = input {
            text.contains(where: \.isNewline)
        } else {
            false
        }
        return try await withInput { attach in
            var basis: Basis?
            if check != nil || needsMultilinePasteCheck {
                let sample = try await attach.read()
                if let check {
                    guard sample.showsLiveRows else { throw Refusal(message: Self.notLive) }
                    guard sample.holder == expected, await check(sample.screen), inputHolder == expected else {
                        throw Refusal(message: BlockedCardStore.changedMessage)
                    }
                }
                if needsMultilinePasteCheck, !sample.bracketedPaste {
                    throw Refusal(message: ComposerRefusal.programNotAcceptingPaste.message)
                }
                if check != nil {
                    let question = atWrite ?? Self.sameQuestion(as: sample)
                    basis = (sample.localWrites, Self.unmoved(
                        since: sample, needsPasteMode: needsMultilinePasteCheck,
                        screen: { (holds?() ?? true) && question($0) }))
                }
            }
            guard holds?() ?? true else { throw Refusal(message: Self.agentChanged) }
            try Task.checkCancellation()
            do {
                return try await write(input, on: attach, restingOn: basis)
            } catch is TypedElsewhere, is ScreenChanged {
                throw Refusal(message: BlockedCardStore.changedMessage)
            }
        }
    }

    func send(
        _ text: String, route: ComposerRoute, attach: AgentAttachStore?, verifying: ComposerWriteVerification? = nil
    ) async -> CheckedSendOutcome {
        await send(text, route: route, verifying: verifying, current: nil, asShellCommand: false)
    }

    func send(
        _ text: String, route: ComposerRoute, attach: AgentAttachStore?, verifying: ComposerWriteVerification? = nil,
        asShellCommand: Bool
    ) async -> CheckedSendOutcome {
        await send(text, route: route, verifying: verifying, current: nil, asShellCommand: asShellCommand)
    }

    /// `current` says whether whoever sends is still the projection that
    /// should: separate from `verifying`, whose session check alone proves
    /// the bound conversation.
    func send(
        _ text: String, route: ComposerRoute, verifying: ComposerWriteVerification?,
        current: (@MainActor @Sendable () -> Bool)?,
        asShellCommand: Bool = false
    ) async -> CheckedSendOutcome {
        let expected = inputHolder
        let started = clock.now()
        var didAttemptWrite = false
        while true {
            do {
                return try await withInput { lease in
                    if let refusal = await verifying?.refusal() {
                        AppLog.event(
                            .warn, .composer, "cmux chat send refused by verification",
                            fields: ["route": "\(route)", "reason": refusal.message, "textLength": "\(text.count)"])
                        return .refused(refusal)
                    }
                    let before = try await lease.read()
                    if route == .chat, expected != before.holder || inputHolder != before.holder {
                        logSendFailure("agentChanged", route: route, snapshot: before)
                        return .refused(.inputNotReady(Self.agentChanged))
                    }
                    guard before.showsLiveRows else {
                        logSendFailure("notLive", route: route, snapshot: before)
                        return .refused(.inputNotReady(Self.notLive))
                    }
                    guard !before.blocked else {
                        logSendFailure("agentBlocked", route: route, snapshot: before)
                        return .refused(.agentBlocked)
                    }
                    guard before.bracketedPaste else {
                        logSendFailure("noBracketedPaste", route: route, snapshot: before)
                        return .refused(.programNotAcceptingPaste)
                    }
                    // The policy read the box a moment ago; this is the read the paste rests on.
                    if route == .chat, let hold = Self.hardHold(in: before.screen, program: before.holder.program) {
                        logSendFailure("hardHold:\(hold)", route: route, snapshot: before)
                        return .refused(.inputNotReady(hold))
                    }
                    try Task.checkCancellation()
                    if asShellCommand, let shellBody = Self.shellCommandBodyToType(text, before: before) {
                        didAttemptWrite = true
                        return await self.sendShellCommand(
                            shellBody, route: route, on: lease, before: before,
                            verifying: verifying, current: current)
                    }
                    if !asShellCommand, Self.isShellMode(before.screen, program: before.holder.program) {
                        let reason = InputBoxState.shellMode("").holdReason(for: before.holder.program)
                        logSendFailure("shellModeHeld", route: route, snapshot: before)
                        return .refused(.inputNotReady(reason))
                    }
                    let pasted: CmuxChatDelivery
                    state.withheld = nil
                    didAttemptWrite = true
                    do {
                        let base = Self.unmoved(
                            since: before, needsPasteMode: true, screen: Self.sameDialog(as: before))
                        let program = before.holder.program
                        // The paste's own turn holds Chat to the same box the read did.
                        let unmoved: CmuxChatCheck = { sight in
                            try base(sight)
                            if route == .chat, let hold = Self.hardHold(in: sight.screen, program: program) {
                                throw Refusal(message: hold)
                            }
                        }
                        pasted = try await write(.paste(text), on: lease, restingOn: (before.localWrites, unmoved))
                    } catch is TypedElsewhere {
                    logSendFailure("typedBeforePaste", route: route, snapshot: before)
                    return .refused(.inputNotReady(Self.typedBeforePaste))
                } catch is ScreenChanged {
                    logSendFailure("screenChangedBeforePaste", route: route, snapshot: before)
                    return .refused(.agentBlocked)
                } catch let error as TerminalAttachInputError {
                    logSendFailure("disconnectedOnPaste", route: route, snapshot: before, error: error)
                    return .failed(Self.disconnected)
                } catch let refusal as Refusal {
                    logSendFailure("refusedOnPaste:\(refusal.message)", route: route, snapshot: before)
                    return .refused(.inputNotReady(refusal.message))
                } catch {
                    logSendFailure("unknownErrorOnPaste", route: route, snapshot: before, error: error)
                    return .outcomeUnknown
                }
                guard pasted != .queued else {
                    logSendFailure("queuedPaste", route: route, snapshot: before)
                    return .refused(.notSubmitted(Self.queuedPaste))
                }
                let want = Self.expectation(of: text, before: before)
                if route == .terminal, want == nil, verifying == nil {
                    guard current?() ?? true, !Task.isCancelled else {
                        return withholding(before, expected: nil, accepted: nil)
                    }
                    do {
                        let unmoved = Self.unmoved(
                            since: before, needsPasteMode: true, screen: Self.sameDialog(as: before))
                        try await write(.keys(["enter"]), on: lease, restingOn: (before.localWrites, unmoved))
                        state.withheld = nil
                        return .submitted
                    } catch is TypedElsewhere {
                        logSendFailure("typedAfterPasteOnImmediateEnter", route: route, snapshot: before)
                        return .refused(.notSubmitted(Self.typedAfterPaste))
                    } catch let error
                        where error is TerminalAttachInputError || error is Refusal || error is ScreenChanged {
                        logSendFailure("withheldOnImmediateEnter", route: route, snapshot: before, error: error)
                        return withholding(before, expected: nil, accepted: nil)
                    } catch {
                        logSendFailure("outcomeUnknownOnImmediateEnter", route: route, snapshot: before, error: error)
                        return .outcomeUnknown
                    }
                }
                // A session recheck rereads the evidence, so its age counts from there.
                let evidenceStarted = clock.now()
                if let refusal = await verifying?.refusal(staged: text) {
                    logSendFailure("refusedAfterPasteVerification:\(refusal.message)", route: route, snapshot: before)
                    return .refused(refusal)
                }
                guard current?() ?? true else { return withholding(before, expected: nil, accepted: nil) }
                let awaitsAgyDraft = want == nil && Self.expectsAgyPastedDraft(text: text, route: route, before: before)
                let beforeAgy = awaitsAgyDraft ? AgyScreen(before.screen) : nil
                let beforeAgyRunning = beforeAgy?.showsRunningTurn ?? false
                let beforeAgyMediaCount = beforeAgy?.attachedMediaCount ?? 0
                let read: CmuxChatSnapshot?
                if awaitsAgyDraft {
                    read = await readSettlingAgyDraft(
                        lease, before: before, beforeRunning: beforeAgyRunning,
                        beforeMediaCount: beforeAgyMediaCount, since: evidenceStarted)
                } else {
                    read = await readSettling(lease, want, since: evidenceStarted)
                }
                if awaitsAgyDraft, let after = read,
                   after.holder == before.holder, after.showsLiveRows, !after.blocked,
                   !beforeAgyRunning, AgyScreen(after.screen).showsRunningTurn,
                   !Self.agyDraftLanded(in: after, beforeMediaCount: beforeAgyMediaCount)
                {
                    // Antigravity CLI already began the turn on paste; do not send a duplicate Enter.
                    state.withheld = nil
                    return .submitted
                }
                guard let after = read, after.holder == before.holder,
                      await agentHolds(before.foreground, after.foreground, text: text, verifying: verifying, current: current),
                      after.showsLiveRows, !after.blocked, after.bracketedPaste, !Task.isCancelled,
                      Self.boxMatches(want, after),
                      !awaitsAgyDraft || Self.agyDraftLanded(in: after, beforeMediaCount: beforeAgyMediaCount),
                      clock.now() - evidenceStarted < Self.enterWindow else {
                    if awaitsAgyDraft, let read, !Self.agyDraftLanded(in: read, beforeMediaCount: beforeAgyMediaCount) {
                        logSendFailure("agyPasteNotSeen", route: route, snapshot: read)
                        return .refused(.notSubmitted(Self.agyPasteNotSeen))
                    }
                    logSendFailure("withheldBeforeEnter", route: route, snapshot: read ?? before)
                    return withholding(before, expected: want, accepted: accepted(read, want))
                }
                do {
                    // The screen with the draft on it, and the input counted before it.
                    // An image send must still show the very rows it was accepted on.
                    let screenGuard: ScreenTest = if want != nil {
                        Self.sameDraft(as: after)
                    } else if awaitsAgyDraft {
                        Self.sameAgyDraft(as: after)
                    } else {
                        Self.sameDialog(as: after)
                    }
                    let unmoved = Self.unmoved(
                        since: after, needsPasteMode: true,
                        screen: screenGuard)
                    try await write(.keys(["enter"]), on: lease, restingOn: (before.localWrites, unmoved))
                    if awaitsAgyDraft {
                        let afterAgy = AgyScreen(after.screen)
                        if let draftAfterPaste = afterAgy.composer?.draft {
                            let mediaAfterPaste = afterAgy.attachedMediaCount
                            let hasPendingInput =
                                !draftAfterPaste.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || mediaAfterPaste > beforeAgyMediaCount
                            if hasPendingInput {
                                try? await clock.sleep(.milliseconds(150))
                                if !Task.isCancelled,
                                   let verify = try? await lease.read(),
                                   verify.holder == before.holder,
                                   verify.foreground == after.foreground,
                                   verify.localWrites == before.localWrites,
                                   verify.showsLiveRows, !verify.blocked, verify.bracketedPaste
                                {
                                    let verifyAgy = AgyScreen(verify.screen)
                                    if !verifyAgy.showsRunningTurn,
                                       verifyAgy.composer?.draft == draftAfterPaste,
                                       verifyAgy.attachedMediaCount == mediaAfterPaste
                                    {
                                        let retryGuard = Self.unmoved(
                                            since: verify, needsPasteMode: true,
                                            screen: Self.sameAgyDraft(as: verify))
                                        try? await write(.keys(["enter"]), on: lease, restingOn: (before.localWrites, retryGuard))
                                    }
                                }
                            }
                        }
                    }
                    state.withheld = nil
                    return .submitted
                } catch is TypedElsewhere {
                    logSendFailure("typedAfterPaste", route: route, snapshot: after)
                    return .refused(.notSubmitted(Self.typedAfterPaste))
                } catch let error
                    where error is TerminalAttachInputError || error is Refusal || error is ScreenChanged {
                    logSendFailure("withheldOnEnter", route: route, snapshot: after, error: error)
                    return withholding(before, expected: want, accepted: accepted(after, want))
                } catch {
                    logSendFailure("outcomeUnknownOnEnter", route: route, snapshot: after, error: error)
                    return .outcomeUnknown
                }
            }
            } catch let refusal as Refusal {
                AppLog.event(
                    .warn, .composer, "cmux chat send refused before paste",
                    fields: ["route": "\(route)", "reason": refusal.message, "textLength": "\(text.count)"])
                return .refused(.inputNotReady(refusal.message))
            } catch is CancellationError {
                AppLog.event(
                    .warn, .composer, "cmux chat send cancelled",
                    fields: ["route": "\(route)", "textLength": "\(text.count)", "didAttemptWrite": "\(didAttemptWrite)"])
                return .failed(Self.disconnected)
            } catch {
                // Retry transient disconnect errors only before any byte is written,
                // so sends triggered during a brief "Reconnecting..." window succeed
                // without risking a duplicate paste.
                if !didAttemptWrite, !Task.isCancelled,
                   clock.now() - started < Self.reconnectWaitBudget
                {
                    try? await clock.sleep(Self.reconnectPollInterval)
                    if !Task.isCancelled { continue }
                }
                AppLog.event(
                    .error, .cmux, "cmux pane unreachable during chat send",
                    fields: ["route": "\(route)", "error": AppLog.describeError(error), "textLength": "\(text.count)"])
                return .failed(Self.disconnected)
            }
        }
    }

    private static let reconnectWaitBudget: Duration = .milliseconds(6000)
    private static let reconnectPollInterval: Duration = .milliseconds(250)

    private func logSendFailure(
        _ reason: String, route: ComposerRoute, snapshot: CmuxChatSnapshot, error: (any Error)? = nil
    ) {
        var fields: [String: String] = [
            "reason": reason,
            "route": "\(route)",
            "program": snapshot.holder.program.rawValue,
            "showsLiveRows": "\(snapshot.showsLiveRows)",
            "blocked": "\(snapshot.blocked)",
            "bracketedPaste": "\(snapshot.bracketedPaste)",
            "localWrites": "\(snapshot.localWrites)",
            "screenExcerpt": AppLog.screenExcerpt(snapshot.screen, maxRows: 18),
        ]
        if let error { fields["error"] = AppLog.describeError(error) }
        AppLog.event(error != nil ? .error : .warn, .composer, "cmux chat submission did not complete", fields: fields)
    }

    /// How long after the paste was acknowledged the evidence for Enter may be
    /// read. A phone on 5G right after a photo upload is slow to read.
    static let enterWindow: Duration = .seconds(10)

    /// How long Chat waits for Antigravity CLI's Bubbletea composer box to render
    /// the pasted text before pressing Enter.
    static let agyPasteSettleWindow: Duration = .seconds(3)

    /// Why Chat may not paste into the box as the fresh read shows it: a draft
    /// or a command already in it, or no box taking messages. A paste would go
    /// on top of it, or be taken for what it is not.
    private static func hardHold(in screen: ANSIScreen, program: ChatProgram) -> String? {
        let state = InputBoxStateDetector.detect(screen, program: program)
        switch state {
        case .text, .shellMode, .disabled, .noComposer: return state.holdReason(for: program)
        case .empty, .overlay, .dialog, .unknown: return nil
        }
    }

    /// The same Agent holds the pane. A new process id passes only for the
    /// same kind of Agent, with the caller's own check of the bound session
    /// made now, after the new id was seen, and the caller still current.
    private func agentHolds(
        _ before: CmuxChatForeground, _ after: CmuxChatForeground, text: String?,
        verifying: ComposerWriteVerification?, current: (@MainActor @Sendable () -> Bool)?
    ) async -> Bool {
        if before == after { return true }
        guard before.kind == after.kind, current?() ?? true, let verifying, verifying.session != nil else {
            return false
        }
        return await verifying.refusal(staged: text) == nil
    }

    private static let shellModeSettleWindow: Duration = .milliseconds(1500)
    private static let shellModeDidNotOpen = String(
        localized: "Typed !, but the Agent didn't enter shell mode. Check the terminal before trying again.")

    private static func isShellMode(_ screen: ANSIScreen, program: ChatProgram) -> Bool {
        if case .shellMode = InputBoxStateDetector.detect(screen, program: program) {
            return true
        }
        if program == .agy, AgyScreen(screen).composer?.mode == .bash {
            return true
        }
        return false
    }

    private static func shellCommandBodyToType(_ text: String, before: CmuxChatSnapshot) -> String? {
        let program = before.holder.program
        guard program.supportsShellMode else { return nil }
        guard !isShellMode(before.screen, program: program) else { return nil }
        return ChatSendRules.shellCommandBody(in: text)
    }

    private func readSettlingShellMode(
        _ lease: CmuxChatAttach,
        before: CmuxChatSnapshot,
        since started: ContinuousClock.Instant
    ) async -> CmuxChatSnapshot? {
        let program = before.holder.program
        var read = try? await lease.read()
        while let current = read,
              current.holder == before.holder,
              current.showsLiveRows,
              !current.blocked,
              current.bracketedPaste,
              !Self.isShellMode(current.screen, program: program),
              clock.now() - started < Self.shellModeSettleWindow
        {
            do { try await clock.sleep(.milliseconds(50)) } catch { return nil }
            read = try? await lease.read()
        }
        return read
    }

    /// Sends a `! <command>` by typing a literal unbracketed `!` keystroke so
    /// the TUI switches into inline shell mode, pasting the command body, and
    /// pressing Enter.
    private func sendShellCommand(
        _ shellBody: String,
        route: ComposerRoute,
        on lease: CmuxChatAttach,
        before: CmuxChatSnapshot,
        verifying: ComposerWriteVerification?,
        current: (@MainActor () -> Bool)?
    ) async -> CheckedSendOutcome {
        let program = before.holder.program
        state.withheld = nil
        do {
            let base = Self.unmoved(
                since: before, needsPasteMode: true, screen: Self.sameDialog(as: before))
            let unmoved: CmuxChatCheck = { sight in
                try base(sight)
                if route == .chat, let hold = Self.hardHold(in: sight.screen, program: program) {
                    throw Refusal(message: hold)
                }
            }
            let typedBang = try await write(.text("!"), on: lease, restingOn: (before.localWrites, unmoved))
            guard typedBang != .queued else {
                logSendFailure("queuedShellBang", route: route, snapshot: before)
                return .refused(.notSubmitted(Self.queuedPaste))
            }
        } catch is TypedElsewhere {
            logSendFailure("typedBeforeShellBang", route: route, snapshot: before)
            return .refused(.inputNotReady(Self.typedBeforePaste))
        } catch is ScreenChanged {
            logSendFailure("screenChangedBeforeShellBang", route: route, snapshot: before)
            return .refused(.agentBlocked)
        } catch let error as TerminalAttachInputError {
            logSendFailure("disconnectedOnShellBang", route: route, snapshot: before, error: error)
            return .failed(Self.disconnected)
        } catch let refusal as Refusal {
            logSendFailure("refusedOnShellBang:\(refusal.message)", route: route, snapshot: before)
            return .refused(.inputNotReady(refusal.message))
        } catch {
            logSendFailure("unknownErrorOnShellBang", route: route, snapshot: before, error: error)
            return .outcomeUnknown
        }

        let bangStarted = clock.now()
        if route == .terminal {
            try? await clock.sleep(.milliseconds(100))
        }
        guard let afterBang = await readSettlingShellMode(lease, before: before, since: bangStarted),
              afterBang.holder == before.holder,
              await agentHolds(before.foreground, afterBang.foreground, text: "!" + shellBody, verifying: verifying, current: current),
              afterBang.showsLiveRows, !afterBang.blocked, afterBang.bracketedPaste, !Task.isCancelled
        else {
            logSendFailure("shellModeInterrupted", route: route, snapshot: before)
            return .refused(.notSubmitted(Self.shellModeDidNotOpen))
        }
        if route == .chat, !Self.isShellMode(afterBang.screen, program: program) {
            logSendFailure("shellModeDidNotOpen", route: route, snapshot: afterBang)
            return .refused(.notSubmitted(Self.shellModeDidNotOpen))
        }

        do {
            let unmoved = Self.unmoved(
                since: afterBang, needsPasteMode: true, screen: Self.sameDialog(as: afterBang))
            let pasted = try await write(.paste(shellBody), on: lease, restingOn: (before.localWrites, unmoved))
            guard pasted != .queued else {
                logSendFailure("queuedShellBody", route: route, snapshot: afterBang)
                return .refused(.notSubmitted(Self.queuedPaste))
            }
        } catch is TypedElsewhere {
            logSendFailure("typedBeforeShellBody", route: route, snapshot: afterBang)
            return .refused(.notSubmitted(Self.typedAfterPaste))
        } catch let error where error is TerminalAttachInputError || error is Refusal || error is ScreenChanged {
            logSendFailure("failedOnShellBody", route: route, snapshot: afterBang, error: error)
            return .refused(.notSubmitted(Self.shellModeDidNotOpen))
        } catch {
            logSendFailure("unknownErrorOnShellBody", route: route, snapshot: afterBang, error: error)
            return .outcomeUnknown
        }

        try? await clock.sleep(.milliseconds(100))
        if let refusal = await verifying?.refusal(staged: "!" + shellBody) {
            logSendFailure("refusedAfterShellPasteVerification:\(refusal.message)", route: route, snapshot: afterBang)
            return .refused(refusal)
        }
        guard let afterPaste = try? await lease.read(),
              afterPaste.holder == before.holder,
              afterPaste.showsLiveRows, !afterPaste.blocked, afterPaste.bracketedPaste, !Task.isCancelled
        else {
            return .refused(.notSubmitted(Self.typedAfterPaste))
        }
        do {
            let unmoved = Self.unmoved(
                since: afterPaste, needsPasteMode: true, screen: Self.sameDialog(as: afterPaste))
            try await write(.keys(["enter"]), on: lease, restingOn: (before.localWrites, unmoved))
            state.withheld = nil
            return .submitted
        } catch is TypedElsewhere {
            logSendFailure("typedAfterShellPaste", route: route, snapshot: afterPaste)
            return .refused(.notSubmitted(Self.typedAfterPaste))
        } catch let error where error is TerminalAttachInputError || error is Refusal || error is ScreenChanged {
            logSendFailure("withheldOnShellEnter", route: route, snapshot: afterPaste, error: error)
            return .refused(.notSubmitted(Self.typedAfterPaste))
        } catch {
            logSendFailure("unknownErrorOnShellEnter", route: route, snapshot: afterPaste, error: error)
            return .outcomeUnknown
        }
    }

    /// What Claude's box should show once `text` is pasted onto the box it
    /// shows in `before`; nil for another program or a box that cannot be read.
    private static func expectation(of text: String, before: CmuxChatSnapshot) -> ClaudeBoxDraft.Expectation? {
        let program = before.holder.program
        guard let rows = ClaudeBoxDraft.rows(in: before.screen, program: program) else { return nil }
        return ClaudeBoxDraft.expectation(afterPasting: text, onto: rows, program: program)
    }

    /// Whether the box shows `want`, or there is nothing it must show.
    private static func boxMatches(_ want: ClaudeBoxDraft.Expectation?, _ snapshot: CmuxChatSnapshot) -> Bool {
        guard let want else { return true }
        guard let rows = ClaudeBoxDraft.rows(in: snapshot.screen, program: snapshot.holder.program) else {
            return false
        }
        return ClaudeBoxDraft.matches(want, rows: rows, width: ClaudeBoxDraft.width(of: snapshot.screen))
    }

    /// Whether Chat should wait for Antigravity CLI's composer box to display the
    /// pasted text before pressing Enter. Only enabled when the pre-paste screen
    /// actually showed an empty message box so unrecognized layouts stay unaffected.
    private static func expectsAgyPastedDraft(
        text: String, route: ComposerRoute, before: CmuxChatSnapshot
    ) -> Bool {
        guard route == .chat, before.holder.program == .agy else { return false }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard let composer = AgyScreen(before.screen).composer else { return false }
        return composer.mode != .bash && composer.draft.isEmpty
    }

    private static func agyDraftLanded(in snapshot: CmuxChatSnapshot, beforeMediaCount: Int) -> Bool {
        let agy = AgyScreen(snapshot.screen)
        guard let composer = agy.composer else { return false }
        return !composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || agy.attachedMediaCount > beforeMediaCount
    }

    private static func sameAgyDraft(as sample: CmuxChatSnapshot) -> ScreenTest {
        let dialogHolds = sameDialog(as: sample)
        let sampleAgy = AgyScreen(sample.screen)
        let draft = sampleAgy.composer?.draft
        let mediaCount = sampleAgy.attachedMediaCount
        return { screen in
            let current = AgyScreen(screen)
            return dialogHolds(screen)
                && current.composer?.draft == draft
                && current.attachedMediaCount == mediaCount
        }
    }

    private func readSettlingAgyDraft(
        _ lease: CmuxChatAttach,
        before: CmuxChatSnapshot,
        beforeRunning: Bool,
        beforeMediaCount: Int,
        since started: ContinuousClock.Instant
    ) async -> CmuxChatSnapshot? {
        var read = try? await lease.read()
        while let current = read,
              current.holder == before.holder,
              current.showsLiveRows,
              !current.blocked,
              current.bracketedPaste,
              !Self.agyDraftLanded(in: current, beforeMediaCount: beforeMediaCount),
              !(!beforeRunning && AgyScreen(current.screen).showsRunningTurn),
              clock.now() - started < Self.agyPasteSettleWindow
        {
            do { try await clock.sleep(.milliseconds(100)) } catch { return nil }
            read = try? await lease.read()
        }
        return read
    }

    /// The pane as it reads once the box shows `want`, when it does within
    /// the window the pasted draft may wait for Enter; else the last read,
    /// which the caller refuses on.
    private func readSettling(
        _ lease: CmuxChatAttach, _ want: ClaudeBoxDraft.Expectation?, since started: ContinuousClock.Instant
    ) async -> CmuxChatSnapshot? {
        var read = try? await lease.read()
        guard want != nil else { return read }
        while let current = read, !Self.boxMatches(want, current), clock.now() - started < Self.enterWindow {
            do { try await clock.sleep(.milliseconds(100)) } catch { return nil }
            read = try? await lease.read()
        }
        return read
    }

    /// Holds while the dialog is as in `sample` and the box still shows the
    /// very rows it showed there, so a draft edited since is not the one
    /// checked.
    private static func sameDraft(as sample: CmuxChatSnapshot) -> ScreenTest {
        let program = sample.holder.program
        let dialogHolds = sameDialog(as: sample)
        let rows = ClaudeBoxDraft.rows(in: sample.screen, program: program)
        return { dialogHolds($0) && ClaudeBoxDraft.rows(in: $0, program: program) == rows }
    }

    /// The rows of a read that showed what the paste should leave, which
    /// nothing may differ from afterwards; nil for any other read.
    private func accepted(_ snapshot: CmuxChatSnapshot?, _ want: ClaudeBoxDraft.Expectation?) -> [String]? {
        guard let snapshot, want != nil, Self.boxMatches(want, snapshot) else { return nil }
        return ClaudeBoxDraft.rows(in: snapshot.screen, program: snapshot.holder.program)
    }

    /// Keeps the paste as one Send it may press Enter for, only where the
    /// box it should leave was derived from the paste (an image send), and
    /// only where the paste went in and Enter is known never to have left.
    private func withholding(
        _ before: CmuxChatSnapshot, expected: ClaudeBoxDraft.Expectation?, accepted: [String]?
    ) -> CheckedSendOutcome {
        let proof: Proof? = expected.map { expectation in accepted.map(Proof.rows) ?? .expected(expectation) }
        state.withheld = proof.map {
            Withheld(
                holder: before.holder, foreground: before.foreground, localWrites: before.localWrites, proof: $0)
        }
        return .refused(.notSubmitted(Self.pastedOnly))
    }

    private static func proves(_ proof: Proof, _ snapshot: CmuxChatSnapshot) -> Bool {
        switch proof {
        case .expected(let expectation): boxMatches(expectation, snapshot)
        case .rows(let rows): ClaudeBoxDraft.rows(in: snapshot.screen, program: snapshot.holder.program) == rows
        }
    }

    var withheldTicket: UUID? { state.withheld?.id }

    func submitWithheld(ticket: UUID, verifying: ComposerWriteVerification?) async -> CheckedSendOutcome {
        await submitWithheld(ticket: ticket, verifying: verifying, current: nil)
    }

    func submitWithheld(
        ticket: UUID, verifying: ComposerWriteVerification?, current: (@MainActor @Sendable () -> Bool)?
    ) async -> CheckedSendOutcome {
        guard let held = state.withheld, held.id == ticket else {
            AppLog.event(.warn, .composer, "cmux withheld submit refused: nothing waiting")
            return .refused(.inputNotReady(Self.nothingWaiting))
        }
        do {
            return try await withInput { lease in
                if let refusal = await verifying?.refusal() {
                    AppLog.event(
                        .warn, .composer, "cmux withheld submit refused by verification",
                        fields: ["reason": refusal.message])
                    return .refused(refusal)
                }
                let now = try await lease.read()
                let sameAgent = await agentHolds(
                    held.foreground, now.foreground, text: nil, verifying: verifying, current: current)
                guard now.holder == held.holder, sameAgent, state.withheld?.id == ticket,
                      now.localWrites == held.localWrites, now.showsLiveRows, !now.blocked, now.bracketedPaste,
                      Self.proves(held.proof, now)
                else {
                    state.withheld = nil
                    logSendFailure("withheldDraftMoved", route: .chat, snapshot: now)
                    return .refused(.inputNotReady(Self.draftMoved))
                }
                try Task.checkCancellation()
                // What this read accepted is all a retry may accept.
                if let rows = ClaudeBoxDraft.rows(in: now.screen, program: now.holder.program) {
                    state.withheld?.proof = .rows(rows)
                }
                let unmoved = Self.unmoved(since: now, needsPasteMode: true, screen: Self.sameDraft(as: now))
                do {
                    try await write(.keys(["enter"]), on: lease, restingOn: (now.localWrites, unmoved))
                    state.withheld = nil
                    return .submitted
                } catch is TypedElsewhere {
                    state.withheld = nil
                    logSendFailure("withheldTypedAfterPaste", route: .chat, snapshot: now)
                    return .refused(.notSubmitted(Self.typedAfterPaste))
                } catch let error
                    where error is TerminalAttachInputError || error is Refusal || error is ScreenChanged {
                    logSendFailure("withheldRetryBlocked", route: .chat, snapshot: now, error: error)
                    return .refused(.notSubmitted(Self.pastedOnly))
                } catch {
                    state.withheld = nil
                    logSendFailure("withheldOutcomeUnknown", route: .chat, snapshot: now, error: error)
                    return .outcomeUnknown
                }
            }
        } catch let refusal as Refusal {
            AppLog.event(
                .warn, .composer, "cmux withheld submit refused",
                fields: ["reason": refusal.message])
            return .refused(.inputNotReady(refusal.message))
        } catch {
            AppLog.event(
                .error, .cmux, "cmux pane unreachable during withheld submit",
                fields: ["error": AppLog.describeError(error)])
            return .failed(Self.disconnected)
        }
    }

    private static func unmoved(
        since sample: CmuxChatSnapshot, needsPasteMode: Bool, screen holds: @escaping ScreenTest
    ) -> CmuxChatCheck {
        { newest in
            guard newest.foreground == sample.foreground else { throw Refusal(message: Self.agentChanged) }
            guard !needsPasteMode || newest.bracketedPaste else {
                throw Refusal(message: ComposerRefusal.programNotAcceptingPaste.message)
            }
            guard holds(newest.screen) else { throw ScreenChanged() }
        }
    }

    /// Holds while no dialog has appeared, gone or changed since `sample`. The
    /// text around it may move, as a working Agent's does.
    private static func sameDialog(as sample: CmuxChatSnapshot) -> ScreenTest {
        let program = sample.holder.program
        let read = BlockedDialogParser.parse(sample.screen, program: program)
        return { BlockedDialogParser.parse($0, program: program) == read }
    }

    /// As `sameDialog`, and where `sample` shows no dialog to compare, every row
    /// has to be unchanged.
    private static func sameQuestion(as sample: CmuxChatSnapshot) -> ScreenTest {
        let dialogHolds = sameDialog(as: sample)
        let showsDialog = BlockedDialogParser.parse(sample.screen, program: sample.holder.program).fingerprint != nil
        let rows = sample.screen.rows
        return { dialogHolds($0) && (showsDialog || $0.rows == rows) }
    }

    static let notLive = String(localized: "cmux did not say this is the live screen, so Kevin sent nothing. Check the terminal and type there.")
    private static let checkLastInput = String(localized: "The previous input may have reached the Agent. Check the terminal before sending again.")
    private static let busy = String(localized: "Another input is still being sent to this terminal.")
    private static let agentChanged = String(localized: "The foreground Agent changed. Reopen Chat before sending.")
    private static let disconnected = String(localized: "The cmux terminal is unavailable. Check the connection and try again.")
    private static let queuedPaste = String(localized: "cmux queued the draft. Check the terminal before pressing Enter.")
    private static let nothingWaiting = String(localized: "Nothing from Kevin is waiting in the input box.")
    private static let draftMoved = String(localized: "The terminal is no longer as the draft was pasted, so Kevin pressed nothing. Check the terminal.")
    private static let pastedOnly = String(localized: "The draft was pasted. Check the terminal before pressing Enter.")
    private static let agyPasteNotSeen = String(localized: "The draft didn't appear in Antigravity CLI's input box, so Kevin did not press Enter. Check the terminal and try again.")
    private static let typedBeforePaste = String(localized: "The terminal was typed into just now, so Kevin sent nothing. Check the terminal, then send again.")
    private static let typedAfterPaste = String(localized: "The terminal was typed into after the draft was pasted, so Kevin did not press Enter. Check the draft in the terminal.")
}
