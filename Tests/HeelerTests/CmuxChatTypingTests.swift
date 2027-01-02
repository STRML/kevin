import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("cmux Chat input")
struct CmuxChatTypingTests {
    @Test func anAnswerUsesTheCheckedWritesReceiptAndAnExplicitRetryCanSettleALostReply() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        let io = typing.blockedScreen
        _ = try await io.readScreen()
        let write = try #require(io.writeAnswer)
        pane.loseAnswer = true
        await #expect(throws: (any Error).self) { _ = try await write(.keys(["2"]), { _ in true }, nil) }
        pane.loseAnswer = false
        let host = CmuxAnswerFence(connection: pane.connectionID, pane: "surface", attachment: 4, sequence: 181)
        pane.answerFence = host
        try await io.prepareAnswerRetry?()
        #expect(try await write(.keys(["2"]), { _ in true }, nil) == host)
        #expect(pane.settles == 1)
        #expect(pane.writes == ["2", "2"])

        pane.answerFence = nil
        await #expect(throws: CmuxFailure.deliveryUnknown) { _ = try await write(.keys(["0"]), { _ in true }, nil) }
        pane.queued = ["1"]
        await #expect(throws: CmuxFailure.deliveryUnknown) { _ = try await write(.keys(["1"]), { _ in true }, nil) }
    }

    @Test func anAgyChoiceTypedFencedCarriesTheHostsAcknowledgmentAndAnUnacknowledgedWriteIsUnknown() async throws {
        let stem = "agy-108-perm-run-command-62x41"
        let pane = Pane()
        pane.program = .agy
        pane.paint = try ScreenFixture.text(stem)
        let typing = CmuxChatTyping(open: { try pane.open() })
        let io = typing.blockedScreen
        let dialog = try #require(BlockedDialogParser.parse(try ScreenFixture.screen(stem), program: .agy).dialog)
        var mayHaveStarted = false
        func answer() async throws -> CmuxAnswerFence? {
            try await TerminalDialogAnswer.send(.option(2), on: dialog, io: io, fenced: true,
                                                deliveryMayHaveStarted: { mayHaveStarted = $0 }, current: { true })
        }
        let host = CmuxAnswerFence(connection: pane.connectionID, pane: "surface", attachment: 4, sequence: 181)

        pane.answerFence = host
        #expect(try await answer() == host)
        #expect(pane.writes == ["2"])

        pane.answerFence = nil
        mayHaveStarted = false
        await #expect(throws: CmuxFailure.deliveryUnknown) { _ = try await answer() }
        #expect(mayHaveStarted)
        #expect(pane.writes == ["2", "2"])

        pane.loseAnswer = true
        await #expect(throws: (any Error).self) { _ = try await answer() }
        pane.loseAnswer = false
        pane.answerFence = host
        #expect(try await answer() == host)
        #expect(pane.settles == 1)
        #expect(pane.writes == ["2", "2", "2", "2"])
    }

    @Test func answerSequenceNumbersAreLocalToAnAttachmentAndConnection() {
        let connection = UUID()
        let write = CmuxAnswerFence(connection: connection, pane: "a", attachment: 4, sequence: 181)
        #expect(!write.follows(write))
        #expect(CmuxAnswerFence(connection: connection, pane: "a", attachment: 5, sequence: 1).follows(write))
        #expect(!CmuxAnswerFence(connection: connection, pane: "a", attachment: 3, sequence: 400).follows(write))
        #expect(!CmuxAnswerFence(connection: connection, pane: "b", attachment: 5, sequence: 400).follows(write))
        #expect(!CmuxAnswerFence(connection: UUID(), pane: "a", attachment: 5, sequence: 400).follows(write))
    }

    @MainActor private final class Pane {
        var connectionID = UUID()
        var pid = 42
        var start = "before"
        var program = ChatProgram.claude
        var connected = true
        var paint = "Allow this action?"
        var blocked = false
        var bracketed = true
        var afterWrite: (() -> Void)?
        var loseAnswer = false
        var canSettle = true
        var settles = 0
        var writeGate: ScriptedTransportCallGate?
        var writes: [String] = []
        var queued: Set<String> = []
        var answerFence: CmuxAnswerFence?
        var frame: CmuxAnswerFence?
        var readDelay: (() -> Void)?
        var closes = 0
        /// What a Terminal view has typed into the pane.
        var localWrites = 0
        var beforeCheckedWrite: (() -> Void)?
        /// Whether the screen read is the live one, not the Mac's scrolled view.
        var live = true
        /// The pane's foreground process as the Host lists it.
        var foregroundPID = 42
        /// What the pane shows once a paste is typed into it, when a test needs it to.
        var echo: ((String) -> String)?
        var claudeRun: UUID?
        var holdsNotice = true
        var foregroundKind: String?
        var foreground: CmuxChatForeground {
            CmuxChatForeground(pid: foregroundPID, kind: foregroundKind ?? program.rawValue)
        }

        private func type(_ input: BlockedScreenIO.Typing) async throws -> CmuxChatDelivery {
            let sent: [String] =
                switch input {
                case .keys(let keys): keys
                case .paste(let text), .text(let text): [text]
                }
            writes += sent
            if let gate = writeGate {
                writeGate = nil
                await gate.waitUntilOpen()
            }
            if case .paste(let pasted) = input, let echo { paint = echo(pasted) }
            afterWrite?()
            if loseAnswer { throw TransportError.coreMutationOutcomeUnknown }
            if !queued.isDisjoint(with: sent) { return .queued }
            return answerFence.map(CmuxChatDelivery.acknowledged) ?? .sent
        }

        func open() throws -> CmuxChatAttach {
            guard connected else { throw TransportError.cancelled }
            return CmuxChatAttach(
                read: {
                    guard self.connected else { throw TransportError.cancelled }
                    self.readDelay?()
                    let holder = CmuxChatHolder(surfaceID: "surface", connectionID: self.connectionID,
                                                pid: self.pid, program: self.program, start: self.start)
                    var screen = ANSIScreenDecoder.decode(self.paint)
                    screen.cmuxFrame = self.frame
                    if let run = self.claudeRun {
                        screen.claudeRun = run
                        screen.cmuxDialogRead = CmuxDialogRead(holder: holder, showsLiveRows: self.live, localWrites: self.localWrites)
                    }
                    return CmuxChatSnapshot(
                        holder: holder, screen: screen, bracketedPaste: self.bracketed, blocked: self.blocked,
                        localWrites: self.localWrites, showsLiveRows: self.live, foreground: self.foreground)
                },
                write: { input in try await self.type(input) },
                writeUnlessTyped: { input, mark, stillShows in
                    self.beforeCheckedWrite?()
                    guard mark == self.localWrites else { throw CmuxChatTyping.TypedElsewhere() }
                    var latest = ANSIScreenDecoder.decode(self.paint)
                    latest.claudeRun = self.claudeRun
                    try stillShows(CmuxChatSight(screen: latest,
                                                 bracketedPaste: self.bracketed, foreground: self.foreground))
                    return try await self.type(input)
                },
                settle: {
                    self.settles += 1
                    guard self.canSettle else { throw TransportError.cancelled }
                },
                close: { self.closes += 1 })
        }
    }

    @Test(arguments: ["spinner", "notice", "draft", "disappeared", "same PID, new run", "view closed"])
    func headsUpRechecksTheOfferAndEmptyPromptInsideTheWriteTurn(change: String) async throws {
        let pane = Pane()
        let original = try ScreenFixture.text("claude-heads-up-52")
        pane.paint = original
        pane.claudeRun = UUID()
        let typing = CmuxChatTyping(open: { try pane.open() })
        let io = typing.blockedScreen
        let sample = try await io.readScreen()
        let shown = try #require(ClaudeHeadsUp.Shown.read(sample))
        var enteredWriteTurn = false
        pane.beforeCheckedWrite = {
            enteredWriteTurn = true
            switch change {
            case "same PID, new run": pane.claudeRun = UUID()
            case "view closed": pane.holdsNotice = false
            case "spinner": pane.paint = original.replacingOccurrences(of: "Working on a task", with: "Reading a file")
            case "notice": pane.paint = original.replacingOccurrences(of: "28 pt", with: "22 pt")
            case "draft": pane.paint = original.replacingOccurrences(of: "❯\u{A0}", with: "❯ draft")
            default: pane.paint = "Ready"
            }
        }
        if change == "spinner" {
            try await shown.send("1", io: io) { pane.holdsNotice }
            #expect(pane.writes == ["1"])
        } else {
            await #expect(throws: HerdrCoreChatTyping.Refusal.self) {
                try await shown.send("1", io: io) { pane.holdsNotice }
            }
            #expect(pane.writes.isEmpty)
        }
        #expect(enteredWriteTurn)
    }

    @Test(arguments: [true, false])
    func aSendIntoAPaneTypedIntoSinceItWasReadPressesNoEnter(beforeThePaste: Bool) async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        if beforeThePaste {
            pane.beforeCheckedWrite = { pane.localWrites = 1 }
        } else {
            pane.afterWrite = { pane.localWrites = 1 }
        }
        let outcome = await typing.send("one", route: .chat, attach: nil)
        #expect(pane.writes == (beforeThePaste ? [] : ["one"]))
        switch outcome {
        case .refused(.inputNotReady) where beforeThePaste: break
        case .refused(.notSubmitted) where !beforeThePaste: break
        default: Issue.record("Reported as \(outcome)")
        }
        // Nothing is in doubt, so the next send goes on its own.
        pane.beforeCheckedWrite = nil
        pane.afterWrite = nil
        _ = try await typing.readScreen()
        #expect(await typing.send("two", route: .chat, attach: nil) == .submitted)
        #expect(pane.settles == 0)
    }

    @Test(arguments: [false, true])
    func nothingRestsOnScreenRowsThatMayBeScrolledBack(afterThePaste: Bool) async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        if afterThePaste {
            pane.afterWrite = { pane.live = false }
        } else {
            pane.live = false
        }
        let outcome = await typing.send("one", route: .chat, attach: nil)
        #expect(pane.writes == (afterThePaste ? ["one"] : []))
        switch outcome {
        case .refused(.inputNotReady) where !afterThePaste: break
        case .refused(.notSubmitted) where afterThePaste: break
        default: Issue.record("Reported as \(outcome)")
        }
        pane.live = false
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) {
            try await typing.blockedScreen.type(.keys(["1"]), whileShowing: { _ in true })
        }
        #expect(pane.writes == (afterThePaste ? ["one"] : []))
    }

    @Test(arguments: [false, true])
    func aDialogThatArrivesAsASendLeavesGetsNothing(afterThePaste: Bool) async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        let dialog = try ScreenFixture.text("claude-02-c1-bash-blocked")
        var leaving = 0
        pane.beforeCheckedWrite = {
            leaving += 1
            if leaving == (afterThePaste ? 2 : 1) { pane.paint = dialog }
        }
        let outcome = await typing.send("one", route: .chat, attach: nil)
        #expect(pane.writes == (afterThePaste ? ["one"] : []))
        switch outcome {
        case .refused(.agentBlocked) where !afterThePaste: break
        case .refused(.notSubmitted) where afterThePaste: break
        default: Issue.record("Reported as \(outcome)")
        }
        #expect(pane.settles == 0)
    }

    @Test(arguments: ["foreground", "paste mode"])
    func aSendStopsWhenThePaneMovesOnAsItsPasteLeaves(moved: String) async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.beforeCheckedWrite = {
            if moved == "foreground" { pane.foregroundPID = 99 } else { pane.bracketed = false }
        }
        let outcome = await typing.send("one", route: .chat, attach: nil)
        if case .refused(.inputNotReady) = outcome {} else { Issue.record("Reported as \(outcome)") }
        #expect(pane.writes.isEmpty)
        #expect(pane.settles == 0)
    }

    @Test func noEnterFollowsAForegroundThatChangedBehindThePaste() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.afterWrite = { pane.foregroundPID = 99 }
        let outcome = await typing.send("one", route: .chat, attach: nil)
        if case .refused(.notSubmitted) = outcome {} else { Issue.record("Reported as \(outcome)") }
        #expect(pane.writes == ["one"])
    }

    @Test func aCardAnswerCheckedOnOneDialogIsNotTypedIntoTheNext() async throws {
        let pane = Pane()
        pane.paint = try ScreenFixture.text("claude-02-c1-bash-blocked")
        let next = try ScreenFixture.text("claude-14-c4-review")
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.beforeCheckedWrite = { pane.paint = next }
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) {
            try await typing.blockedScreen.type(.keys(["1"]), whileShowing: { _ in true })
        }
        #expect(pane.writes.isEmpty)
        #expect(pane.settles == 0)
    }

    @Test func aCardIsNotAnsweredOnceThePaneWasTypedIntoSinceItWasRead() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.beforeCheckedWrite = { pane.localWrites = 1 }
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) {
            try await typing.blockedScreen.type(.keys(["1"]), whileShowing: { _ in true })
        }
        #expect(pane.writes.isEmpty)
    }

    @Test func aSendPastesOnceAndSubmitsOnlyOnTheOriginalForegroundAndConnection() async throws {
        for change in ["none", "process", "pid reuse", "connection", "disconnect", "blocked", "lost acknowledgement"] {
            let pane = Pane()
            let typing = CmuxChatTyping(open: { try pane.open() })
            _ = try await typing.readScreen()
            pane.afterWrite = {
                switch change {
                case "process": pane.pid += 1
                case "pid reuse": pane.start = "after"
                case "connection": pane.connectionID = UUID()
                case "disconnect": pane.connected = false
                case "blocked": pane.blocked = true
                case "lost acknowledgement": pane.loseAnswer = true
                default: break
                }
            }
            let outcome = await typing.send("one\ntwo", route: .chat, attach: nil)
            #expect(pane.writes == (change == "none" ? ["one\ntwo", "enter"] : ["one\ntwo"]), "\(change)")
            #expect((outcome == .submitted) == (change == "none"), "\(change)")
            if change == "lost acknowledgement" { #expect(outcome == .outcomeUnknown) }
            #expect(pane.closes == 2)
            pane.afterWrite = nil
        }
    }

    @Test func disconnectedSendNeverReplaysOnReconnect() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.connected = false
        guard case .failed = await typing.send("offline", route: .chat, attach: nil) else {
            Issue.record("A disconnected Send must return a visible failure")
            return
        }
        pane.connected = true
        #expect(await typing.send("online", route: .chat, attach: nil) == .submitted)
        #expect(pane.writes == ["online", "enter"])
    }

    @Test func sendCannotTypeIntoTheReplacementForTheAgentChatLastRead() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.pid += 1
        guard case .refused = await typing.send("for the previous agent", route: .chat, attach: nil) else {
            Issue.record("The former foreground changed before Send")
            return
        }
        #expect(pane.writes.isEmpty)
    }

    @Test func aChatSendRequiresAReadAndRefusesTheReadThatChangedHolder() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        guard case .refused = await typing.send("without a read", route: .chat, attach: nil) else {
            Issue.record("Chat sent without a holder")
            return
        }
        _ = try await typing.readScreen()
        pane.start = "another process"
        _ = try await typing.readScreen()
        guard case .refused = await typing.send("for previous holder", route: .chat, attach: nil) else {
            Issue.record("Chat sent immediately after a holder change")
            return
        }
        #expect(pane.writes.isEmpty)
    }

    @Test(arguments: ["paste", "enter", "card"])
    func uncertainInputHoldsAllInputUntilTheHostAnswersAndWarnsOnce(lost: String) async throws {
        let pane = Pane()
        let state = CmuxChatTyping.InputState()
        let typing = CmuxChatTyping(state: state, open: { try pane.open() })
        let card = typing.blockedScreen
        _ = try await card.readScreen()
        pane.afterWrite = { pane.loseAnswer = lost != "enter" || pane.writes.last == "enter" }
        if lost == "card" {
            await #expect(throws: (any Error).self) { try await card.type(.keys(["1"])) { _ in true } }
        } else {
            #expect(await typing.send("draft", route: .chat, attach: nil) == .outcomeUnknown)
        }
        let first = lost == "card" ? ["1"] : lost == "paste" ? ["draft"] : ["draft", "enter"]
        #expect(pane.writes == first)
        pane.afterWrite = nil
        pane.loseAnswer = false
        pane.canSettle = false
        pane.connectionID = UUID()
        let resumed = CmuxChatTyping(state: state, open: { try pane.open() })
        _ = try await resumed.readScreen()
        await #expect(throws: (any Error).self) { try await resumed.press(["1"]) }
        #expect(pane.writes == first)
        pane.canSettle = true
        if lost == "card" {
            await #expect(throws: HerdrCoreChatTyping.Refusal.self) {
                try await resumed.blockedScreen.type(.keys(["1"])) { _ in true }
            }
        } else {
            guard case .refused(.inputNotReady) = await resumed.send("retry", route: .chat, attach: nil) else {
                Issue.record("The first settled retry should only warn")
                return
            }
        }
        #expect(pane.writes == first)
        #expect(pane.settles == 2)
        #expect(await resumed.send("new", route: .chat, attach: nil) == .submitted)
        #expect(pane.writes == first + ["new", "enter"])
    }

    @Test func simultaneousSendAndCardActionCanOnlyWriteOneDraft() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        let gate = ScriptedTransportCallGate()
        pane.writeGate = gate
        let first = Task { await typing.send("first", route: .chat, attach: nil) }
        await gate.waitForEntry()
        let second = await typing.send("second", route: .chat, attach: nil)
        await #expect(throws: (any Error).self) { try await typing.blockedScreen.type(.keys(["1"])) { _ in true } }
        await gate.open()
        #expect(await first.value == .submitted)
        guard case .refused = second else {
            Issue.record("The second Send ran during the first paste")
            return
        }
        #expect(pane.writes == ["first", "enter"])
    }

    @Test func latePostPasteVerificationCannotPressEnter() async throws {
        let pane = Pane()
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.readDelay = { if !pane.writes.isEmpty { clock.advance(.seconds(11)) } }
        guard case .refused(.notSubmitted) = await typing.send("late", route: .chat, attach: nil) else {
            Issue.record("Submitted beyond the verification window")
            return
        }
        #expect(pane.writes == ["late"])
        pane.readDelay = nil
    }

    @Test func theWindowCountsFromThePasteAcknowledgementAndHoldsTenSeconds() async throws {
        for (slowPaste, slowRead, submitted) in [(8, 0, true), (0, 8, true), (11, 0, true), (0, 11, false)] {
            let pane = Pane()
            let clock = ManualClock()
            let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
            _ = try await typing.readScreen()
            pane.afterWrite = { clock.advance(.seconds(slowPaste)) }
            pane.readDelay = { if !pane.writes.isEmpty { clock.advance(.seconds(slowRead)) } }
            let outcome = await typing.send("draft", route: .chat, attach: nil)
            #expect((outcome == .submitted) == submitted, "paste \(slowPaste) read \(slowRead)")
        }
    }

    @Test(arguments: ["same kind", "other kind", "no session proof"])
    func aChangedForegroundPidPassesOnlyForTheSameAgentKindWithTheSessionProven(change: String) async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.afterWrite = {
            pane.foregroundPID = 99
            if change == "other kind" { pane.foregroundKind = "codex" }
        }
        let proof = ComposerWriteVerification(session: { _ in true })
        let outcome = await typing.send(
            "draft", route: .chat, attach: nil, verifying: change == "no session proof" ? nil : proof)
        #expect((outcome == .submitted) == (change == "same kind"), "\(change)")
        #expect(pane.writes == (change == "same kind" ? ["draft", "enter"] : ["draft"]), "\(change)")
        pane.afterWrite = nil
    }

    @Test func aQueuedPasteIsNotSubmittedAndHoldsTheNextSendUntilTheUserIsWarned() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.queued = ["draft"]
        guard case .refused(.notSubmitted) = await typing.send("draft", route: .chat, attach: nil) else {
            Issue.record("A queued paste was submitted or called uncertain")
            return
        }
        // The queued draft shows on no screen yet, so pasting again would type it twice.
        guard case .refused(.inputNotReady) = await typing.send("draft", route: .chat, attach: nil) else {
            Issue.record("The next Send went ahead of the warning")
            return
        }
        #expect(pane.writes == ["draft"])
        #expect(pane.settles == 1)
        #expect(await typing.send("next", route: .chat, attach: nil) == .submitted)
    }

    @Test func aCardPressesNothingAfterItsPasteWasQueued() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        pane.queued = ["note"]
        try await typing.paste("note")
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) { try await typing.press(["enter"]) }
        #expect(pane.writes == ["note"])
    }

    @Test func aQueuedEnterOrCardKeyCountsAsSent() async throws {
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.queued = ["enter", "1"]
        #expect(await typing.send("draft", route: .chat, attach: nil) == .submitted)
        try await typing.press(["1"])
        try await typing.press(["2"])
        #expect(pane.writes == ["draft", "enter", "1", "2"])
        #expect(pane.settles == 0)
    }

    @Test func theEnterWindowStartsAtTheSessionRecheckWhenThereIsOne() async throws {
        for slow in ["paste", "read after the recheck"] {
            let pane = Pane()
            let clock = ManualClock()
            let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
            _ = try await typing.readScreen()
            if slow == "paste" { pane.afterWrite = { clock.advance(.seconds(11)); pane.afterWrite = nil } }
            let recheck = ComposerWriteVerification(session: { _ in
                if slow != "paste" { pane.readDelay = { clock.advance(.seconds(11)) } }
                return true
            })
            let outcome = await typing.send("draft", route: .chat, attach: nil, verifying: recheck)
            #expect((outcome == .submitted) == (slow == "paste"), "\(slow)")
        }
    }

    @Test func aCardAnswerRequiresTheSameDialogAndTheSameAgent() async throws {
        for change in ["none", "screen", "process", "connection"] {
            let pane = Pane()
            let typing = CmuxChatTyping(open: { try pane.open() })
            let card = typing.blockedScreen
            _ = try await card.readScreen()
            switch change {
            case "screen": pane.paint = "Another question"
            case "process": pane.pid += 1
            case "connection": pane.connectionID = UUID()
            default: break
            }
            do {
                try await card.type(.keys(["down", "enter"])) { screen in
                    screen.rows.first?.text == "Allow this action?"
                }
                #expect(change == "none")
            } catch {
                #expect(change != "none")
            }
            #expect(pane.writes == (change == "none" ? ["down", "enter"] : []))
        }
    }

    @Test(arguments: [
        (ChatProgram.claude, "claude-02-c1-bash-blocked", BlockedDialogKind.claudeBash),
        (.claude, "claude-14-c4-review", .claudeQuestionReview),
        (.codex, "codex-01-x1-exec", .codexExec),
        (.codex, "codex-05-x3-q2", .codexQuestion),
    ])
    func capturedCardsAnswerThroughTheCmuxAttach(program: ChatProgram, fixture: String, kind: BlockedDialogKind) async throws {
        let pane = Pane()
        pane.program = program
        pane.blocked = true
        pane.paint = try ScreenFixture.text(fixture)
        let typing = CmuxChatTyping(open: { try pane.open() })
        pane.claudeRun = program == .claude ? UUID() : nil
        let fence = CmuxAnswerFence(connection: pane.connectionID, pane: "surface", attachment: 1, sequence: 10)
        pane.frame = fence
        pane.answerFence = fence
        let io = typing.blockedScreen
        let time = ManualClock()
        let pacedClock = BlockedCardClock(now: time.clock.now, sleep: { duration in
            if duration >= .seconds(1) { try await time.parkedSleep(for: duration) }
            else { try await time.clock.sleep(duration) }
        })
        let store = BlockedCardStore(program: program, io: io, clock: pacedClock)
        if program == .claude {
            let request = ChatPendingRequest(
                entryID: ChatEntryID("call"), callID: "call", kind: kind == .claudeBash ? .command : .question,
                toolName: kind == .claudeBash ? "Bash" : "AskUserQuestion",
                summary: kind == .claudeBash ? "touch c1.txt" : "Which colors?")
            store.captureSessionCheck = { ("session", { true }) }
            store.readRexRequests = { [request] }
            store.update(transcript: ChatTranscript(pendingRequests: [request]), recordEnd: 41)
        }
        store.update(activity: .blocked)
        store.show()
        defer { store.end() }
        try #require(await time.parks(for: .seconds(1)))
        guard case .card(let shown) = store.content else {
            Issue.record("Expected the captured \(kind) card")
            return
        }
        #expect(shown.dialog.kind == kind)
        pane.afterWrite = {
            pane.paint = ""
            pane.blocked = false
            pane.frame = CmuxAnswerFence(connection: fence.connection, pane: fence.pane,
                                         attachment: fence.attachment, sequence: fence.sequence + 1)
        }
        await store.perform(.choose(ordinal: 1), shownCard: shown)
        #expect(pane.writes == ["1"])
        pane.afterWrite = nil
    }

    // MARK: Claude rewrites a pasted image path as a chip

    private static let imagePath = "/Users/me/.heeler/staged/image.png"

    /// Claude's box (52 columns, measured on 2.1.333 as `[Image #1]` within
    /// two seconds of a paste of a path alone) around `typed`.
    private static func claudeBox(width: Int = 52, _ typed: String...) -> String {
        let rule = String(repeating: "─", count: width)
        let rows = typed.enumerated().map { $0.offset == 0 ? "❯ \($0.element)" : "  \($0.element)" }
        return ([rule] + rows + [rule]).joined(separator: "\n") + "\n"
    }

    /// Shows `chipped` once `rereads` reads have followed the paste.
    private static func rewrites(_ pane: Pane, into chipped: String, afterReads rereads: Int) {
        var reads = 0
        pane.readDelay = {
            guard pane.writes.contains(where: { $0 != "enter" }) else { return }
            reads += 1
            if reads >= rereads { pane.paint = chipped }
        }
    }

    @Test func anImagePathPastedAloneIsSubmittedOnlyOnceClaudeHasMadeItAChip() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        Self.rewrites(pane, into: Self.claudeBox("[Image #1]"), afterReads: 4)
        pane.afterWrite = {
            if pane.writes.last == "enter" { #expect(pane.paint == Self.claudeBox("[Image #1]")) }
        }
        #expect(await typing.send(Self.imagePath + " ", route: .chat, attach: nil) == .submitted)
        #expect(pane.writes == [Self.imagePath + " ", "enter"])
    }

    @Test func aChipThatNeverComesLeavesTheDraftPastedWithNoEnter() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        guard case .refused(.notSubmitted) = await typing.send(Self.imagePath, route: .chat, attach: nil) else {
            Issue.record("Enter went in without the chip")
            return
        }
        #expect(pane.writes == [Self.imagePath])
    }

    @Test func aChipThatWasThereBeforeThePasteIsNotTheChipForIt() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("[Image #1]")
        let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        guard case .refused(.notSubmitted) = await typing.send(Self.imagePath, route: .terminal, attach: nil) else {
            Issue.record("Enter went in on the old chip")
            return
        }
        #expect(pane.writes == [Self.imagePath])
    }

    @Test func aSecondChipAppendedToAnOldOneIsTheChipForThePaste() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("[Image #1]")
        let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        Self.rewrites(pane, into: Self.claudeBox("[Image #1] [Image #2]"), afterReads: 2)
        #expect(await typing.send(Self.imagePath, route: .terminal, attach: nil) == .submitted)
        #expect(pane.writes == [Self.imagePath, "enter"])
    }

    @Test func eachImagePathOfAPasteNeedsItsOwnChip() async throws {
        let two = Self.imagePath + " /Users/me/.heeler/staged/second.jpg"
        for (chipped, submitted) in [("[Image #1]", false), ("[Image #1] [Image #2]", true)] {
            let pane = Pane()
            pane.paint = Self.claudeBox("")
            let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
            _ = try await typing.readScreen()
            Self.rewrites(pane, into: Self.claudeBox(chipped), afterReads: 2)
            let outcome = await typing.send(two, route: .chat, attach: nil)
            #expect((outcome == .submitted) == submitted, "\(chipped)")
            #expect(pane.writes == (submitted ? [two, "enter"] : [two]), "\(chipped)")
        }
    }

    @Test func aChipTheBoxWrapsAcrossRowsStillCounts() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox(width: 12, "")
        let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        Self.rewrites(pane, into: Self.claudeBox(width: 12, "[Image", "#1]"), afterReads: 2)
        #expect(await typing.send(Self.imagePath, route: .chat, attach: nil) == .submitted)
    }

    @Test func aPathInsideWordsStaysTextSoNothingWaitsForAChip() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        let text = "look at \(Self.imagePath) please"
        pane.echo = { Self.claudeBox($0) }
        #expect(await typing.send(text, route: .chat, attach: nil) == .submitted)
        #expect(pane.writes == [text, "enter"])
        #expect(clock.sleeps.isEmpty)
    }

    @Test func aPastedTextChipIsNotWaitedFor() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        let long = String(repeating: "word ", count: 400)
        Self.rewrites(pane, into: Self.claudeBox("[Pasted text #1 +1 lines]"), afterReads: 1)
        #expect(await typing.send(long, route: .chat, attach: nil) == .submitted)
        #expect(clock.sleeps.isEmpty)
    }

    @Test func otherProgramsKeepTheirPathsAsText() async throws {
        let pane = Pane()
        pane.program = .codex
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        #expect(await typing.send(Self.imagePath, route: .chat, attach: nil) == .submitted)
        #expect(clock.sleeps.isEmpty)
    }

    // MARK: A paste left in the box for Enter

    /// Send it for the ticket the typing holds.
    private func submit(
        _ typing: CmuxChatTyping, verifying: ComposerWriteVerification?
    ) async -> CheckedSendOutcome {
        await typing.submitWithheld(ticket: typing.withheldTicket ?? UUID(), verifying: verifying)
    }

    /// A send whose paste went in and whose Enter was withheld, with the box
    /// showing `typed`.
    private func withheldPaste(
        _ pane: Pane, state: CmuxChatTyping.InputState = .init()
    ) async throws -> CmuxChatTyping {
        pane.paint = Self.claudeBox("")
        let typing = CmuxChatTyping(state: state, open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.echo = { _ in Self.claudeBox("[Image #1]") }
        pane.afterWrite = { pane.foregroundPID = 99 }
        guard case .refused(.notSubmitted) = await typing.send(Self.imagePath, route: .chat, attach: nil) else {
            Issue.record("The paste was not withheld")
            return typing
        }
        pane.afterWrite = nil
        pane.echo = nil
        pane.foregroundPID = 42
        return typing
    }

    @Test func aPasteLeftInTheBoxIsSubmittedByEnterAlone() async throws {
        let pane = Pane()
        let typing = try await withheldPaste(pane)
        #expect(typing.withheldTicket != nil)
        #expect(await submit(typing, verifying: nil) == .submitted)
        #expect(pane.writes == [Self.imagePath, "enter"])
        #expect(typing.withheldTicket == nil)
        guard case .refused = await submit(typing, verifying: nil) else {
            Issue.record("Enter went in twice")
            return
        }
        #expect(pane.writes == [Self.imagePath, "enter"])
    }

    @Test(arguments: ["typed since", "connection", "new process", "box empty", "other text", "dialog", "not live", "blocked", "session"])
    func sendItPressesNothingOnceWhatWasCheckedHasMoved(change: String) async throws {
        let pane = Pane()
        let typing = try await withheldPaste(pane)
        switch change {
        case "typed since": pane.localWrites = 1
        case "connection": pane.connectionID = UUID()
        case "new process": pane.start = "after"
        case "box empty": pane.paint = Self.claudeBox("")
        case "other text": pane.paint = Self.claudeBox("something else")
        case "dialog": pane.paint = try ScreenFixture.text("claude-02-c1-bash-blocked")
        case "not live": pane.live = false
        case "blocked": pane.blocked = true
        default: break
        }
        let proof = change == "session" ? ComposerWriteVerification(session: { _ in false }) : nil
        guard case .refused = await submit(typing, verifying: proof) else {
            Issue.record("Enter went in after \(change)")
            return
        }
        #expect(pane.writes == [Self.imagePath], "\(change)")
    }

    @Test func aNewProcessIdPassesForTheSameAgentKindOnlyWithTheSessionProven() async throws {
        for proven in [true, false] {
            let pane = Pane()
            let typing = try await withheldPaste(pane)
            pane.foregroundPID = 77
            let proof = proven ? ComposerWriteVerification(session: { _ in true }) : nil
            #expect((await submit(typing, verifying: proof) == .submitted) == proven, "\(proven)")
        }
    }

    @Test func aQueuedPasteIsNotOfferedForEnterAndANewSendDropsTheOldOne() async throws {
        let queuedPane = Pane()
        queuedPane.queued = ["draft"]
        let queued = CmuxChatTyping(open: { try queuedPane.open() })
        _ = try await queued.readScreen()
        _ = await queued.send("draft", route: .chat, attach: nil)
        #expect(queued.withheldTicket == nil)

        let pane = Pane()
        let typing = try await withheldPaste(pane)
        pane.paint = Self.claudeBox("")
        pane.echo = { Self.claudeBox($0) }
        #expect(await typing.send("next", route: .chat, attach: nil) == .submitted)
        #expect(typing.withheldTicket == nil)
    }

    @Test func aReconnectedTypingSharingThePaneStateStillHoldsTheDraftButNotForANewConnection() async throws {
        let pane = Pane()
        let state = CmuxChatTyping.InputState()
        _ = try await withheldPaste(pane, state: state)
        pane.connectionID = UUID()
        let resumed = CmuxChatTyping(state: state, open: { try pane.open() })
        _ = try await resumed.readScreen()
        guard case .refused = await submit(resumed, verifying: nil) else {
            Issue.record("Enter went into another connection")
            return
        }
        #expect(pane.writes == [Self.imagePath])
    }

    @Test func theProjectionsComposerSendPassesTheWithheldDraftThroughAndStopsWhenNoLongerCurrent() async throws {
        let pane = Pane()
        let typing = try await withheldPaste(pane)
        final class Current: @unchecked Sendable { var now = true }
        let current = Current()
        let send = CmuxComposerSend(typing: { typing }, isCurrent: { current.now })
        let ticket = try #require(send.withheldTicket)
        current.now = false
        guard case .failed = await send.submitWithheld(ticket: ticket, verifying: nil) else {
            Issue.record("A superseded projection pressed Enter")
            return
        }
        #expect(pane.writes == [Self.imagePath])
        current.now = true
        #expect(await send.submitWithheld(ticket: ticket, verifying: nil) == .submitted)
        #expect(pane.writes == [Self.imagePath, "enter"])
    }

    // MARK: A path pasted into the input from terminal mode

    @Test(arguments: ["empty box", "draft in box"])
    func aStagedPathIsPastedIntoTheInputBoxWithNoEnter(box: String) async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox(box == "empty box" ? "" : "look at")
        let typing = CmuxChatTyping(open: { try pane.open() })
        try await typing.pasteIntoInput(Self.imagePath)
        #expect(pane.writes == [Self.imagePath])
    }

    @Test(arguments: ["dialog", "not live", "no box", "typed since read"])
    func aStagedPathIsNotPastedWhereNoInputBoxIsReadyForIt(state: String) async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        switch state {
        case "dialog": pane.paint = try ScreenFixture.text("claude-02-c1-bash-blocked")
        case "not live": pane.live = false
        case "no box": pane.paint = "plain output"
        default: pane.beforeCheckedWrite = { pane.localWrites = 1 }
        }
        let typing = CmuxChatTyping(open: { try pane.open() })
        await #expect(throws: (any Error).self) { try await typing.pasteIntoInput(Self.imagePath) }
        #expect(pane.writes.isEmpty, "\(state)")
    }

    // MARK: What the box must hold

    @Test(arguments: ["Please inspect cat.png", "/Users/me/cat.png please", "see /Users/me/cat.png"])
    func proseThatEndsInAnImageNameWaitsForNoChip(prose: String) async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.echo = { Self.claudeBox($0) }
        #expect(await typing.send(prose, route: .chat, attach: nil) == .submitted)
        #expect(pane.writes == [prose, "enter"])
        #expect(clock.sleeps.isEmpty)
    }

    @Test func aBoxWithTheRightChipCountButOtherTextIsNotTheDraft() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        Self.rewrites(pane, into: Self.claudeBox("stranger [Image #1]"), afterReads: 2)
        guard case .refused(.notSubmitted) = await typing.send(Self.imagePath, route: .chat, attach: nil) else {
            Issue.record("Enter went in on another draft")
            return
        }
        #expect(pane.writes == [Self.imagePath])
    }

    @Test func textAroundAPathStaysAfterTheChipInTheBox() async throws {
        let text = "/Users/me/.heeler/staged/a.png\nwhat is this"
        for (shown, submitted) in [("[Image #1]what is this", true), ("what is this [Image #1]", false)] {
            let pane = Pane()
            pane.paint = Self.claudeBox("")
            let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
            _ = try await typing.readScreen()
            Self.rewrites(pane, into: Self.claudeBox(shown), afterReads: 2)
            let outcome = await typing.send(text, route: .chat, attach: nil)
            #expect((outcome == .submitted) == submitted, "\(shown)")
        }
    }

    @Test func aDraftChangedAfterTheSuccessfulPollGetsNoEnterAndNoSendIt() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        Self.rewrites(pane, into: Self.claudeBox("[Image #1]"), afterReads: 2)
        var checked = 0
        pane.beforeCheckedWrite = {
            checked += 1
            if checked == 2 { pane.paint = Self.claudeBox("[Image #1] edited on the Mac") }
        }
        guard case .refused(.notSubmitted) = await typing.send(Self.imagePath, route: .chat, attach: nil) else {
            Issue.record("Enter went in on a changed draft")
            return
        }
        #expect(pane.writes == [Self.imagePath])
        // The rewrite helper repaints the chip on every read, which would hide the edit.
        pane.readDelay = nil
        #expect(pane.paint == Self.claudeBox("[Image #1] edited on the Mac"))
        guard case .refused = await submit(typing, verifying: nil) else {
            Issue.record("Send it pressed Enter on a changed draft")
            return
        }
        #expect(pane.writes == [Self.imagePath])
    }

    @Test func aChipThatCameAfterTheWindowCanStillBeSentAsTheDraftItWas() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        guard case .refused(.notSubmitted) = await typing.send(Self.imagePath, route: .chat, attach: nil) else {
            Issue.record("Enter went in without the chip")
            return
        }
        #expect(typing.withheldTicket != nil)
        pane.paint = Self.claudeBox("[Image #1]")
        #expect(await submit(typing, verifying: nil) == .submitted)
        #expect(pane.writes == [Self.imagePath, "enter"])
    }

    @Test func noTicketRemainsWhereEnterMayHaveLeftOrAPasteMayHaveLeftSinceTheOne() async throws {
        let pane = Pane()
        let typing = try await withheldPaste(pane)
        #expect(typing.withheldTicket != nil)
        pane.afterWrite = { pane.loseAnswer = true }
        #expect(await submit(typing, verifying: nil) == .outcomeUnknown)
        #expect(typing.withheldTicket == nil)

        let second = Pane()
        let again = try await withheldPaste(second)
        second.paint = Self.claudeBox("")
        second.afterWrite = { second.loseAnswer = true }
        #expect(await again.send("newer", route: .chat, attach: nil) == .outcomeUnknown)
        #expect(again.withheldTicket == nil)
    }

    @Test func aTicketOfAnEarlierPasteDoesNotPressEnterForALaterOne() async throws {
        let pane = Pane()
        let typing = try await withheldPaste(pane)
        let old = try #require(typing.withheldTicket)
        pane.paint = Self.claudeBox("")
        pane.echo = { _ in Self.claudeBox("[Image #1]") }
        pane.afterWrite = { pane.foregroundPID = 99 }
        _ = await typing.send(Self.imagePath, route: .chat, attach: nil)
        pane.afterWrite = nil
        pane.echo = nil
        pane.foregroundPID = 42
        let current = try #require(typing.withheldTicket)
        #expect(current != old)
        guard case .refused = await typing.submitWithheld(ticket: old, verifying: nil) else {
            Issue.record("An old ticket pressed Enter")
            return
        }
        #expect(!pane.writes.contains("enter"))
        #expect(await typing.submitWithheld(ticket: current, verifying: nil) == .submitted)
    }

    @Test(arguments: ["no binding", "binding", "binding refuses", "superseded"])
    func theProjectionsSendTakesANewPidOnlyOnTheCallersOwnSessionProofCheckedAfterTheNewPid(
        case name: String
    ) async throws {
        final class Flag: @unchecked Sendable { var current = true }
        let flag = Flag()
        let pane = Pane()
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.afterWrite = { pane.foregroundPID = 99 }
        var sessionSawNewPid: [Bool] = []
        let proof: ComposerWriteVerification? = name == "no binding" ? nil
            : ComposerWriteVerification(session: { _ in
                sessionSawNewPid.append(pane.foregroundPID == 99)
                return name != "binding refuses"
            })
        let send = CmuxComposerSend(typing: { typing }, isCurrent: { flag.current })
        if name == "superseded" { pane.afterWrite = { pane.foregroundPID = 99; flag.current = false } }
        let outcome = await send.send("draft", route: .chat, attach: nil, verifying: proof)
        #expect((outcome == .submitted) == (name == "binding"), "\(name)")
        #expect(pane.writes.contains("enter") == (name == "binding"), "\(name)")
        if name == "binding" { #expect(sessionSawNewPid.last == true) }
    }

    @Test func aSendItBoundToTheCallersSessionChecksItAfterTheNewPidToo() async throws {
        let pane = Pane()
        let typing = try await withheldPaste(pane)
        pane.foregroundPID = 77
        var sawNewPid = false
        let proof = ComposerWriteVerification(session: { _ in sawNewPid = pane.foregroundPID == 77; return true })
        #expect(await submit(typing, verifying: proof) == .submitted)
        #expect(sawNewPid)
    }

    @Test(arguments: ["before the read", "after the read", "at the write turn"])
    func aStagedPathIsNotPastedOnceTheAgentItWasAddedToIsNotInThePane(when: String) async throws {
        final class Occupant: @unchecked Sendable { var holds = true }
        let occupant = Occupant()
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        switch when {
        case "before the read": occupant.holds = false
        case "after the read": pane.readDelay = { occupant.holds = false }
        default: pane.beforeCheckedWrite = { occupant.holds = false }
        }
        let typing = CmuxChatTyping(open: { try pane.open() })
        await #expect(throws: (any Error).self) {
            try await typing.pasteIntoInput(Self.imagePath, holds: { occupant.holds })
        }
        #expect(pane.writes.isEmpty, "\(when)")
    }

    @Test(arguments: ["[Image #1] edited on the Mac", "[Image #2]"])
    func aTicketMintedAfterAnAcceptedReadKeepsThatReadsRowsExactly(changed: String) async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        pane.echo = { _ in Self.claudeBox("[Image #1]") }
        var checked = 0
        pane.beforeCheckedWrite = {
            checked += 1
            if checked == 2 { pane.paint = Self.claudeBox(changed) }
        }
        guard case .refused(.notSubmitted) = await typing.send(Self.imagePath, route: .chat, attach: nil) else {
            Issue.record("Enter went in on a changed draft")
            return
        }
        #expect(typing.withheldTicket != nil)
        guard case .refused = await submit(typing, verifying: nil) else {
            Issue.record("Send it matched a box other than the one that was read")
            return
        }
        #expect(pane.writes == [Self.imagePath])
    }

    @Test func ordinaryTextIsSentAsBuild44DidWithNoBoxCheckAndNoTicket() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        #expect(await typing.send("draft", route: .chat, attach: nil) == .submitted)
        #expect(pane.writes == ["draft", "enter"])
        #expect(clock.sleeps.isEmpty)
        #expect(typing.withheldTicket == nil)
        pane.afterWrite = { pane.foregroundPID = 99 }
        _ = await typing.send("again", route: .chat, attach: nil)
        #expect(typing.withheldTicket == nil)
    }

    @Test func aLateChipTicketIsLockedToTheRowsItsFirstSendItAccepted() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("")
        let typing = CmuxChatTyping(clock: ManualClock().clock, open: { try pane.open() })
        _ = try await typing.readScreen()
        guard case .refused(.notSubmitted) = await typing.send(Self.imagePath, route: .chat, attach: nil) else {
            Issue.record("Enter went in without the chip")
            return
        }
        pane.paint = Self.claudeBox("[Image #1]")
        pane.beforeCheckedWrite = {
            pane.paint = Self.claudeBox("[Image #2]")
            pane.beforeCheckedWrite = nil
        }
        guard case .refused = await submit(typing, verifying: nil) else {
            Issue.record("Enter went in on a box that changed under it")
            return
        }
        #expect(typing.withheldTicket != nil)
        guard case .refused = await submit(typing, verifying: nil) else {
            Issue.record("A second Send it accepted the changed chip")
            return
        }
        #expect(pane.writes == [Self.imagePath])
        #expect(typing.withheldTicket == nil)
    }

    @Test(arguments: ["draft in the box", "shell mode"])
    func aChatSendIntoABoxThatIsNotEmptyOnTheFreshReadIsRefusedUnsent(state: String) async throws {
        let pane = Pane()
        pane.paint = state == "shell mode"
            ? Self.claudeBox("").replacingOccurrences(of: "❯", with: "!") + ""
            : Self.claudeBox("an earlier paste")
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        guard case .refused(.inputNotReady) = await typing.send("again", route: .chat, attach: nil) else {
            Issue.record("A second paste went on top of what the box held")
            return
        }
        #expect(pane.writes.isEmpty)
        #expect(typing.withheldTicket == nil)
    }

    @Test func aTerminalSendStillGoesOnTopOfADraftInTheBox() async throws {
        let pane = Pane()
        pane.paint = Self.claudeBox("an earlier paste")
        let typing = CmuxChatTyping(open: { try pane.open() })
        _ = try await typing.readScreen()
        #expect(await typing.send("more", route: .terminal, attach: nil) == .submitted)
        #expect(pane.writes == ["more", "enter"])
    }

    @Test func aDraftThatAppearsBetweenTheReadAndThePasteStopsAChatSendNotATerminalOne() async throws {
        for route in [ComposerRoute.chat, .terminal] {
            let pane = Pane()
            pane.paint = Self.claudeBox("")
            let typing = CmuxChatTyping(open: { try pane.open() })
            _ = try await typing.readScreen()
            pane.beforeCheckedWrite = { pane.paint = Self.claudeBox("typed on the Mac") }
            let outcome = await typing.send("new", route: route, attach: nil)
            if route == .chat {
                guard case .refused(.inputNotReady) = outcome else {
                    Issue.record("A Chat paste went on top of a draft that appeared after the read: \(outcome)")
                    return
                }
                #expect(pane.writes.isEmpty)
            } else {
                #expect(outcome == .submitted)
                #expect(pane.writes == ["new", "enter"])
            }
        }
    }

    /// Ratchet: `press(_:)` with no screen check (used by Action Queue after it already
    /// verified the screen) must NOT perform a redundant thrown-away `attach.read()`.
    @Test func pressWithoutCheckSkipsRedundantScreenRead() async throws {
        let pane = Pane()
        var reads = 0
        pane.readDelay = { reads += 1 }
        let typing = CmuxChatTyping(open: { try pane.open() })
        try await typing.press(["1"])
        #expect(pane.writes == ["1"])
        #expect(reads == 0)
    }

    @Test func agyChatSendWaitsForPastedDraftBeforePressingEnter() async throws {
        let empty = try ScreenFixture.text("agy-02-idle-empty-120x40")
        let draft = try ScreenFixture.text("agy-14-idle-draft-oneline-120x40")
        let pane = Pane()
        pane.program = .agy
        pane.paint = empty
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()

        var postPasteReads = 0
        pane.readDelay = {
            guard pane.writes == ["Always allow isn't consistently working again in agy"] else { return }
            postPasteReads += 1
            if postPasteReads >= 3 {
                pane.paint = draft
            }
        }
        pane.afterWrite = {
            if pane.writes.last == "enter" {
                pane.paint = empty
            }
        }

        let outcome = await typing.send("Always allow isn't consistently working again in agy", route: .chat, attach: nil)
        #expect(outcome == .submitted)
        #expect(postPasteReads == 3)
        #expect(pane.writes == ["Always allow isn't consistently working again in agy", "enter"])
    }

    @Test func agyChatSendRetriesEnterOnceIfDraftStaysInComposerBox() async throws {
        let empty = try ScreenFixture.text("agy-02-idle-empty-120x40")
        let draft = try ScreenFixture.text("agy-14-idle-draft-oneline-120x40")
        let pane = Pane()
        pane.program = .agy
        pane.paint = empty
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()

        var enterCount = 0
        pane.echo = { _ in draft }
        pane.afterWrite = {
            if pane.writes.last == "enter" {
                enterCount += 1
                // First Enter swallowed by Bubbletea; second Enter submits and clears box.
                if enterCount >= 2 {
                    pane.paint = empty
                }
            }
        }

        let outcome = await typing.send("hello agy", route: .chat, attach: nil)
        #expect(outcome == .submitted)
        #expect(pane.writes == ["hello agy", "enter", "enter"])
    }

    @Test func agyChatSendRefusesInsteadOfClaimingSubmittedWhenPasteNeverAppears() async throws {
        let empty = try ScreenFixture.text("agy-02-idle-empty-120x40")
        let pane = Pane()
        pane.program = .agy
        pane.paint = empty
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()

        // Paste never shows up in agy's composer box -> must refuse, not press Enter or lie `.submitted`.
        let outcome = await typing.send("dropped paste", route: .chat, attach: nil)
        guard case .refused(.notSubmitted) = outcome else {
            Issue.record("Expected .refused(.notSubmitted) when agy paste never landed, got \(outcome)")
            return
        }
        #expect(pane.writes == ["dropped paste"])
    }

    @Test func sendRetriesTransientDisconnectDuringReconnectBeforeWriting() async throws {
        let empty = try ScreenFixture.text("agy-02-idle-empty-120x40")
        let draft = try ScreenFixture.text("agy-14-idle-draft-oneline-120x40")
        let pane = Pane()
        pane.program = .agy
        pane.paint = empty
        pane.echo = { _ in draft }
        pane.afterWrite = {
            if pane.writes.last == "enter" { pane.paint = empty }
        }
        let clock = ManualClock()
        var openAttempts = 0
        let typing = CmuxChatTyping(clock: clock.clock, open: {
            openAttempts += 1
            if openAttempts <= 2 {
                throw URLError(.cannotConnectToHost)
            }
            return try pane.open()
        })
        // Seed screenHolder on an initial successful open.
        openAttempts = 3
        _ = try await typing.readScreen()
        openAttempts = 0

        let outcome = await typing.send("hello reconnect", route: .chat, attach: nil)
        #expect(outcome == .submitted)
        #expect(openAttempts == 3)
        #expect(pane.writes == ["hello reconnect", "enter"])
    }

    // MARK: Antigravity CLI image-only sends (bug report 20261230-194107-0f83c3)

    private static func agyBoxWithMediaChip(attachedCount: Int) -> String {
        let rule = String(repeating: "─", count: 78)
        var lines: [String] = []
        if attachedCount > 0 {
            let detail = attachedCount == 1 ? " (file, 243 KB, image/jpeg)" : ""
            lines.append("  ▸ 📎 \(attachedCount) media attached\(detail)  (ctrl+o to expand)")
        }
        lines += [rule, "> ", rule, "  ? for shortcuts"]
        return lines.joined(separator: "\n") + "\n"
    }

    @Test func agyImageOnlySendSubmitsOnceAttachedMediaChipAppearsWithoutDuplicateEnter() async throws {
        let empty = Self.agyBoxWithMediaChip(attachedCount: 0)
        let oneAttached = Self.agyBoxWithMediaChip(attachedCount: 1)
        let pane = Pane()
        pane.program = .agy
        pane.paint = empty
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()

        var readsAfterPaste = 0
        pane.readDelay = {
            guard pane.writes.contains("/var/empty/staged/photo.jpg "), !pane.writes.contains("enter") else { return }
            readsAfterPaste += 1
            if readsAfterPaste >= 2 { pane.paint = oneAttached }
        }
        pane.afterWrite = {
            if pane.writes.last == "enter" {
                pane.paint = empty
            }
        }

        let outcome = await typing.send("/var/empty/staged/photo.jpg ", route: .chat, attach: nil)
        #expect(outcome == .submitted)
        #expect(pane.writes == ["/var/empty/staged/photo.jpg ", "enter"])
    }

    @Test func agyImageOnlyRetryWaitsForMediaCountToIncrease() async throws {
        let oneAttached = Self.agyBoxWithMediaChip(attachedCount: 1)
        let twoAttached = Self.agyBoxWithMediaChip(attachedCount: 2)
        let empty = Self.agyBoxWithMediaChip(attachedCount: 0)
        let pane = Pane()
        pane.program = .agy
        pane.paint = oneAttached
        let clock = ManualClock()
        let typing = CmuxChatTyping(clock: clock.clock, open: { try pane.open() })
        _ = try await typing.readScreen()

        // Existing 1 media attached alone must not satisfy a new paste.
        let refused = await typing.send("/var/empty/staged/second.jpg ", route: .chat, attach: nil)
        guard case .refused(.notSubmitted) = refused else {
            Issue.record("Expected refusal when media count stayed at 1, got \(refused)")
            return
        }
        #expect(pane.writes == ["/var/empty/staged/second.jpg "])

        // Once the chip increments to 2 media attached, Enter is sent.
        pane.writes.removeAll()
        pane.echo = { _ in twoAttached }
        pane.afterWrite = {
            if pane.writes.last == "enter" { pane.paint = empty }
        }
        let submitted = await typing.send("/var/empty/staged/second.jpg ", route: .chat, attach: nil)
        #expect(submitted == .submitted)
        #expect(pane.writes == ["/var/empty/staged/second.jpg ", "enter"])
    }

    @Test func composerAddMenuFingerprintIgnoresClosureChurnAndTracksVisibleState() {
        func makeActions(canBegin: Bool) -> AgentComposerActions {
            AgentComposerActions(
                canBegin: canBegin,
                attachLinkCount: 0,
                takePhoto: {},
                addImage: {},
                pasteImage: {},
                addFile: {},
                showAttachLinks: {},
                openTerminal: nil,
                isOpeningTerminal: false,
                showChanges: nil,
                startAgent: nil,
                manageSnippets: {},
                showSkills: nil,
                showWorktreeDetails: nil,
                renameAgent: nil,
                renameWorkspace: nil,
                closeAgent: {},
                backToConsole: {})
        }

        let baseA = makeActions(canBegin: true)
        let baseB = makeActions(canBegin: true)
        let disabled = makeActions(canBegin: false)

        let fpA = ComposerAddMenuFingerprint(actions: baseA, linkAccessibilityValue: nil, usesChatEmeraldAccent: true)
        let fpB = ComposerAddMenuFingerprint(actions: baseB, linkAccessibilityValue: nil, usesChatEmeraldAccent: true)
        let fpDisabled = ComposerAddMenuFingerprint(actions: disabled, linkAccessibilityValue: nil, usesChatEmeraldAccent: true)
        let fpWithLinks = ComposerAddMenuFingerprint(actions: baseA, linkAccessibilityValue: "2 links", usesChatEmeraldAccent: true)

        #expect(fpA == fpB)
        #expect(fpA != fpDisabled)
        #expect(fpA != fpWithLinks)
    }
}
