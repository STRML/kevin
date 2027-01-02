import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// The Blocked card against captured screens: what it shows, the keys it
/// sends and when, and how it knows they worked.
@MainActor
@Suite("Blocked card store", .timeLimit(.minutes(1)))
struct BlockedCardStoreTests {
    @MainActor
    private struct ScriptChat {
        let pane: FakePane
        let store: BlockedCardStore
        let clock = ManualClock()
        let poll = ChatPendingRequest(entryID: ChatEntryID("poll"), callID: "poll", kind: .command,
                                      toolName: "Poll", summary: "Waiting for the script")
        let stamp = CmuxDialogRead(holder: .init(surfaceID: "pane", connectionID: UUID(), pid: 42,
                                                program: .claude, start: "birth"), showsLiveRows: true, localWrites: 0)

        init(_ fixture: String, live: Bool = true, terminalTypesBeforeWrite: Bool = false,
             readGate: ScriptedTransportCallGate? = nil, manuallyTimed: Bool = false,
             afterSequence: Int? = nil, loseReply: Bool = false, replyGate: ScriptedTransportCallGate? = nil,
             prepareRetry: ScriptedTransportCallGate? = nil, terminalInputAfterFirstWrite: Bool = false,
             defaults: UserDefaults = .standard) throws {
            let pane = FakePane(try Self.screen(fixture, stamp: stamp, live: live))
            self.pane = pane
            let clock = self.clock
            var io = BlockedScreenIO.unavailable
            io.checksVisibleClaudeDialogs = true
            io.readScreen = {
                let sample = try await pane.read()
                if let readGate { await readGate.waitUntilOpen() }
                return sample
            }
            let changedMessage = BlockedCardStore.changedMessage
            io.typeWhileShowing = { input, check in
                var screen = try await pane.read()
                let alreadyTyped = await !pane.keys.isEmpty
                if terminalTypesBeforeWrite || (terminalInputAfterFirstWrite && alreadyTyped), let read = screen.cmuxDialogRead {
                    screen.cmuxDialogRead = CmuxDialogRead(holder: read.holder, showsLiveRows: read.showsLiveRows,
                                                          localWrites: read.localWrites + 1)
                }
                guard await check(screen) else {
                    throw HerdrCoreChatTyping.Refusal(message: changedMessage)
                }
                switch input {
                case .keys(let keys): await pane.send(keys)
                case .paste(let text), .text(let text): await pane.paste(text)
                }
            }
            if let prepareRetry { io.prepareAnswerRetry = { await prepareRetry.waitUntilOpen() } }
            let readAndType = io.typeWhileShowing
            if let afterSequence {
                let fence = CmuxAnswerFence(connection: stamp.holder.connectionID, pane: "pane", attachment: 1, sequence: afterSequence)
                io.writeAnswer = { input, check, atWrite in
                    guard let readAndType else { throw TransportError.cancelled }
                    try await readAndType(input) { screen in
                        guard await check(screen) else { return false }
                        if let atWrite { return await atWrite(screen) }
                        return true
                    }
                    if atWrite == nil, let replyGate { await replyGate.waitUntilOpen() }
                    if loseReply { throw CmuxFailure.deliveryUnknown }
                    return fence
                }
            }
            io.sendHeadsUpDigit = { digit, stamp, authorized in
                guard let readAndType else { throw TransportError.cancelled }
                try await readAndType(.keys([digit])) { screen in
                    guard screen.cmuxDialogRead == stamp else { return false }
                    return await authorized(screen)
                }
            }
            store = BlockedCardStore(
                program: .claude,
                io: io,
                timing: BlockedCardStore.Timing(deliveryPollInterval: .seconds(1)),
                clock: clock.parking(from: manuallyTimed ? .zero : .seconds(1)), defaults: defaults)
            let poll = self.poll
            store.captureSessionCheck = { ("script", { true }) }
            store.readRexRequests = { [poll] }
            store.readRexRecordEnd = { 41 }
            store.update(transcript: BlockedCardStoreTests.transcript(pending: [poll]), recordEnd: 41)
            store.update(activity: .working)
        }

        static func screen(_ fixture: String, stamp: CmuxDialogRead, live: Bool = true, writes: Int = 0, sequence: Int = 10) throws -> ANSIScreen {
            var screen = try ScreenFixture.screen(fixture)
            screen.cmuxDialogRead = CmuxDialogRead(holder: stamp.holder, showsLiveRows: live, localWrites: writes)
            screen.cmuxFrame = .init(connection: stamp.holder.connectionID, pane: "pane", attachment: 1, sequence: sequence)
            screen.claudeRun = stamp.holder.connectionID
            return screen
        }

        static func reaches(_ condition: () -> Bool) async -> Bool {
            var budget = PollBudget(.seconds(5))
            while !condition() {
                guard budget.hasTimeLeft else { return false }
                try? await Task.sleep(for: .milliseconds(1))
                budget.charge()
            }
            return true
        }

        static func entered(_ gate: ScriptedTransportCallGate) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while await gate.entryCount == 0 && clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return await gate.entryCount > 0
        }

        func tick() async throws {
            try #require(await clock.pass(.seconds(1)))
            try #require(await clock.parks(for: .seconds(1)))
        }
    }

    @Test(arguments: ["claude-39-c8-phone-question-titled-rule", "claude-41-c8-phone-question2-padded-rule",
                      "claude-14-c4-review", "claude-02-c1-bash-blocked", "claude-16-c6-exitplan-1"])
    func workingClaudeShowsOnlyTheDialogThatTwoReadsAgreeOn(fixture: String) async throws {
        let chat = try ScriptChat(fixture)
        let store = chat.store
        defer { store.end() }
        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        #expect(await chat.pane.reads == 1)
        #expect(store.content == .none)
        try await chat.tick()
        guard case .card(let card) = store.content else {
            Issue.record("Expected the script's dialog after two reads")
            return
        }
        #expect(card.request == nil)
        #expect(card.rexRecordEnd == 41)
        await chat.pane.show(try ScriptChat.screen("claude-01-ready", stamp: chat.stamp))
        try await chat.tick()
        #expect(store.content == .card(card))
        try await chat.tick()
        #expect(store.content == .card(card))
        try await chat.tick()
        #expect(store.content == .none)
    }

    @Test func blockedClaudeShowsDialogOnFirstReadAndTransitionsWithoutHysteresis() async throws {
        let chat = try ScriptChat("claude-02-c1-bash-blocked")
        let store = chat.store
        defer { store.end() }
        store.update(activity: .blocked)
        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        #expect(await chat.pane.reads == 1)
        guard case .card(let first) = store.content else {
            Issue.record("Expected blocked Claude dialog to surface on the first screen read without waiting for a second read")
            return
        }
        // A back-to-back different dialog while blocked must replace immediately without 3s hysteresis.
        await chat.pane.show(try ScriptChat.screen("claude-16-c6-exitplan-1", stamp: chat.stamp, sequence: 11))
        try await chat.tick()
        guard case .card(let second) = store.content else {
            Issue.record("Expected back-to-back blocked Claude dialog to replace immediately")
            return
        }
        #expect(second.dialog.fingerprint != first.dialog.fingerprint)
    }

    @Test(arguments: [AgentStatus.idle, .working, .unknown, .blocked, .done])
    func aVisibleScriptQuestionSurvivesStatusChangesAndStillAnswers(initial: AgentStatus) async throws {
        let chat = try ScriptChat("claude-39-c8-phone-question-titled-rule")
        let store = chat.store
        defer { store.end() }
        var reports: [UUID?] = []
        store.onVisibleClaudeDialogChange = { reports.append($0) }
        store.update(transcript: Self.transcript(), recordEnd: 41)
        store.readRexRequests = { [] }
        store.update(activity: ChatAgentActivity(initial))
        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        if initial != .blocked {
            #expect(store.content == .none)
            try await chat.tick()
        }
        guard case .card(let question) = store.content else {
            Issue.record("Expected the live question after \(initial == .blocked ? "first" : "two") sample(s)")
            return
        }
        for status in [AgentStatus.idle, .done, .unknown] {
            store.update(activity: ChatAgentActivity(status))
            #expect(store.content == .card(question))
            try await chat.tick()
            #expect(store.content == .card(question))
        }
        #expect(reports == [chat.stamp.holder.connectionID])
        await chat.pane.react(to: ["1"], with: try ScriptChat.screen("claude-01-ready", stamp: chat.stamp, sequence: 11))
        await store.perform(.choose(ordinal: 1), shownCard: question)
        #expect(await chat.pane.keys == [["1"]])
        try await chat.tick()
        try await chat.tick()
        #expect(store.content == .none)
        #expect(reports == [chat.stamp.holder.connectionID, nil])
    }

    @Test(arguments: ["claude-heads-up-52", "claude-heads-up-100", "claude-heads-up-100-short", "claude-heads-up-52-short"])
    func headsUpOffersADigitWithoutBlockingTheComposer(fixture: String) async throws {
        let chat = try ScriptChat(fixture)
        let store = chat.store
        defer { store.end() }
        var reports: [UUID?] = []
        store.onVisibleClaudeDialogChange = { reports.append($0) }
        store.update(transcript: Self.transcript(), recordEnd: 41)
        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        let shown = try #require(store.headsUp)
        #expect(shown.offer.heading == "Heads up")
        #expect(shown.offer.text == (fixture.hasSuffix("short") ? "The fixture is ready." :
            "In compact chat, the tap area on tool rows is now about 28 pt, smaller than the 44 pt you were told earlier."))
        #expect(shown.offer.options.map(\.label) == ["Learn more", "Knew this already", "Dismiss"])
        #expect(!store.replacesComposer)
        #expect(reports.isEmpty)
        let clear = try ScriptChat.screen("claude-01-ready", stamp: chat.stamp, sequence: 11)
        await chat.pane.react(to: ["0"], with: clear)
        try await store.answerHeadsUp("0", shown: shown)
        #expect(await chat.pane.keys == [["0"]])
        #expect(await chat.pane.pastes.isEmpty)
        store.update(transcript: Self.transcript(), recordEnd: 42)
        try await chat.tick()
        #expect(store.headsUp == nil)
    }

    @Test func anotherReadOfTheSameHeadsUpCannotOfferASecondAnswer() async throws {
        let chat = try ScriptChat("claude-heads-up-52", afterSequence: 10)
        defer { chat.store.end() }
        chat.store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        let shown = try #require(chat.store.headsUp)
        try await chat.store.answerHeadsUp("2", shown: shown)
        await chat.pane.show(try ScriptChat.screen("claude-01-ready", stamp: chat.stamp))
        try await chat.tick()
        await chat.pane.show(try ScriptChat.screen("claude-heads-up-52", stamp: chat.stamp))
        try await chat.tick()
        #expect(chat.store.headsUpAnswered)
        await #expect(throws: (any Error).self) { try await chat.store.answerHeadsUp("2", shown: shown) }
        #expect(await chat.pane.keys == [["2"]])
    }

    @Test(arguments: ["claude-01-ready", "claude-10-c4-focus-next"])
    func onlyANewerScreenCanCloseASentQuestion(replacement: String) async throws {
        let original = "claude-39-c8-phone-question-titled-rule"
        let chat = try ScriptChat(original, afterSequence: 10)
        let store = chat.store
        defer { store.end() }
        store.show()
        try await chat.tick()
        guard case .card(let card) = store.content else { Issue.record("missing original question"); return }
        await store.perform(.choose(ordinal: 1), shownCard: card)
        let receipt = try #require(store.delivery)
        #expect(receipt.phase == .sent)
        #expect(receipt.request.selection == card.dialog.option(1)?.label)
        // Even a clean screen at the write fence cannot confirm the answer.
        await chat.pane.show(try ScriptChat.screen(replacement, stamp: chat.stamp, sequence: 10))
        try await chat.tick()
        #expect(store.delivery === receipt)
        // A different capture of "Which size?" has the same active page and choices.
        let replay = try ScriptChat.screen("claude-41-c8-phone-question2-padded-rule", stamp: chat.stamp, sequence: 11)
        let replayDialog = try #require(ClaudeDialogParser.parse(replay).dialog)
        try #require(card.dialog.fingerprint.matches(replayDialog.fingerprint))
        await chat.pane.show(replay)
        try await chat.tick()
        #expect(store.delivery === receipt)
        await store.perform(.choose(ordinal: 1), shownCard: card)
        #expect(await chat.pane.keys == [["1"]])
        await chat.pane.show(try ScriptChat.screen(replacement, stamp: chat.stamp, sequence: 12))
        try await chat.tick()
        #expect(store.delivery == nil)
        if replacement != "claude-01-ready" {
            try await chat.tick()
            guard case .card(let next) = store.content else { Issue.record("missing next question"); return }
            #expect(next.dialog.fingerprint != card.dialog.fingerprint)
        }
        // A late replay of the old question cannot bring it back.
        await chat.pane.show(try ScriptChat.screen(original, stamp: chat.stamp, sequence: 10))
        try await chat.tick()
        #expect(store.content != .card(card))
    }

    @Test func multiSelectKeepsTheSubmittedChoicesUntilANewerPageArrives() async throws {
        let fixture = "claude-10-c4-focus-next"
        let chat = try ScriptChat(fixture, afterSequence: 10)
        let store = chat.store
        defer { store.end() }
        store.show()
        try await chat.tick()
        guard case .card(let card) = store.content else { Issue.record("missing captured multi-select"); return }
        #expect(card.dialog.focus.checked == [1, 3])
        await store.perform(.submitSelection([1, 3]), shownCard: card)
        let receipt = try #require(store.delivery)
        #expect(receipt.phase == .sent)
        #expect(receipt.request.selection == "Red, Blue")
        await chat.pane.show(try ScriptChat.screen("claude-11-c4-q2", stamp: chat.stamp, sequence: 10))
        try await chat.tick()
        #expect(store.delivery === receipt)
        await chat.pane.show(try ScriptChat.screen(fixture, stamp: chat.stamp, sequence: 11))
        try await chat.tick()
        #expect(store.delivery === receipt)
        await store.perform(.submitSelection([1, 3]), shownCard: card)
        #expect(await chat.pane.keys == [["enter"]])
        await chat.pane.show(try ScriptChat.screen("claude-11-c4-q2", stamp: chat.stamp, sequence: 12))
        try await chat.tick()
        #expect(store.delivery == nil)
        try await chat.tick()
        guard case .card(let next) = store.content else { Issue.record("missing captured second question"); return }
        #expect(next.dialog.subject.question == "Which size?")
    }

    @Test func onlyANewerTranscriptResolvingTheAnsweredCallClosesItsReceipt() async throws {
        let fixture = "claude-10-c4-focus-next"
        let gate = ScriptedTransportCallGate()
        let chat = try ScriptChat(fixture, afterSequence: 10, replyGate: gate)
        let store = chat.store
        let call = QuestionFormTests.claudeRequest
        store.readRexRequests = { [call] }
        store.update(transcript: Self.transcript(pending: [call]), recordEnd: 41)
        defer { store.end() }
        store.show()
        try await chat.tick()
        guard case .card(let card) = store.content else { Issue.record("missing recorded question"); return }
        let submit = Task { await store.perform(.submitSelection([1, 3]), shownCard: card) }
        guard await ScriptChat.entered(gate) else {
            await gate.open(); await submit.value; Issue.record("write did not reach its receipt"); return
        }
        #expect(store.delivery?.phase == .answering)
        #expect(store.delivery?.request.selection == "Red, Blue")
        store.update(transcript: Self.transcript(resolved: [call]), recordEnd: 42)
        await gate.open()
        await submit.value
        let receipt = try #require(store.delivery)
        #expect(receipt.phase == .sent)
        store.update(transcript: Self.transcript(resolved: [call]), recordEnd: 42)
        #expect(store.delivery === receipt)
        store.update(transcript: Self.transcript(pending: [call], resolved: [chat.poll]), recordEnd: 43)
        #expect(store.delivery === receipt)
        store.update(transcript: Self.transcript(resolved: [call]), recordEnd: 44)
        #expect(store.delivery == nil)
        await chat.pane.show(try ScriptChat.screen(fixture, stamp: chat.stamp, sequence: 11))
        try await chat.tick()
        #expect(store.content == .none)
    }

    @Test(arguments: ["different process", "different call", "old question"])
    func aResolvedQuestionOnlySuppressesTheOriginalProcessAndCallAfterReconnect(_ scenario: String) async throws {
        let fixture = "claude-10-c4-focus-next"
        let chat = try ScriptChat(fixture, afterSequence: 10)
        let store = chat.store
        let oldCall = QuestionFormTests.claudeRequest
        defer { store.end() }
        store.readRexRequests = { [oldCall] }
        store.update(transcript: Self.transcript(pending: [oldCall]), recordEnd: 41)
        store.show()
        try await chat.tick()
        guard case .card(let shown) = store.content else { Issue.record("missing original question"); return }
        await store.perform(.submitSelection([1, 3]), shownCard: shown)
        try #require(store.delivery?.phase == .sent)
        store.update(transcript: Self.transcript(resolved: [oldCall]), recordEnd: 42)
        try #require(store.delivery == nil)
        store.cmuxConnectionChanged(false)

        let prior = chat.stamp.holder
        let stamp = CmuxDialogRead(holder: .init(surfaceID: prior.surfaceID, connectionID: UUID(), pid: prior.pid,
                                                 program: prior.program, start: scenario == "different process" ? "new birth" : prior.start),
                                   showsLiveRows: true, localWrites: 0)
        let nextCall = scenario == "different call"
            ? ChatPendingRequest(entryID: ChatEntryID("new-ask"), callID: "new-ask", kind: .question,
                                 toolName: oldCall.toolName, summary: oldCall.summary, questions: oldCall.questions)
            : oldCall
        store.readRexRequests = { [nextCall] }
        store.update(transcript: Self.transcript(pending: [nextCall]), recordEnd: 43)
        await chat.pane.show(try ScriptChat.screen(fixture, stamp: stamp, sequence: 1))
        store.cmuxConnectionChanged(true)
        for _ in 0..<3 { try await chat.tick() }
        if scenario == "old question" {
            #expect(store.content == .none)
        } else {
            guard case .card(let current) = store.content else { Issue.record("new ask was suppressed: \(scenario)"); return }
            #expect(current.request?.callID == nextCall.callID)
            #expect(current.cmuxRead?.holder == stamp.holder)
        }
        #expect(await chat.pane.keys == [["enter"]])
    }

    @Test func unconfirmedNoticeRetriesTheSelectedDigitOnce() async throws {
        let fixture = "claude-heads-up-52"
        let chat = try ScriptChat(fixture, afterSequence: 10)
        let store = chat.store
        defer { store.end() }
        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        let shown = try #require(store.headsUp)
        try await store.answerHeadsUp("2", shown: shown)
        let receipt = try #require(store.headsUpDelivery)
        try #require(await chat.clock.pass(.seconds(5)))
        await receipt.deadline?.value
        #expect(receipt.phase == .notDelivered)
        #expect(await chat.pane.keys == [["2"]])
        await chat.pane.show(try ScriptChat.screen(fixture, stamp: chat.stamp, sequence: 11))
        async let first: Void = store.retryDelivery(receipt)
        async let duplicate: Void = store.retryDelivery(receipt)
        _ = await (first, duplicate)
        #expect(await chat.pane.keys == [["2"], ["2"]])
        #expect(store.headsUpDelivery?.phase == .sent)
    }

    @Test func aQuestionStartingWhileNoticeRetryWaitsKeepsTheFailedNoticePinned() async throws {
        let notice = "claude-heads-up-52"
        let prepare = ScriptedTransportCallGate()
        let questionWrite = ScriptedTransportCallGate()
        let chat = try ScriptChat(notice, afterSequence: 10, loseReply: true,
                                  replyGate: questionWrite, prepareRetry: prepare)
        let store = chat.store
        defer {
            store.end()
            Task { await prepare.open(); await questionWrite.open() }
        }
        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        let shown = try #require(store.headsUp)
        await #expect(throws: ClaudeHeadsUp.DeliveryUnknown.self) { try await store.answerHeadsUp("2", shown: shown) }
        let receipt = try #require(store.headsUpDelivery)
        let retry = Task { await store.retryDelivery(receipt) }
        try #require(await ScriptChat.entered(prepare))

        let question = try ScriptChat.screen("claude-39-c8-phone-question-titled-rule", stamp: chat.stamp, sequence: 11)
        await chat.pane.show(question)
        try await chat.tick()
        try await chat.tick()
        guard case .card(let card) = store.content else { Issue.record("missing concurrent question"); return }
        await chat.pane.react(to: ["1"], with: try ScriptChat.screen(notice, stamp: chat.stamp, sequence: 12))
        let answer = Task { await store.perform(.choose(ordinal: 1), shownCard: card) }
        try #require(await ScriptChat.entered(questionWrite))
        await prepare.open()
        await retry.value

        #expect(store.progress == .acting)
        #expect(store.headsUpDelivery === receipt)
        #expect(receipt.phase == .notDelivered)
        await #expect(throws: (any Error).self) { try await store.answerHeadsUp("2", shown: shown) }
        #expect(await chat.pane.keys == [["2"], ["1"]])
        await questionWrite.open()
        await answer.value
    }

    @Test func refusingARetryInsideTheWriteLaneKeepsThePriorUncertainNotice() async throws {
        let fixture = "claude-heads-up-52"
        let chat = try ScriptChat(fixture, afterSequence: 10, loseReply: true, terminalInputAfterFirstWrite: true)
        let store = chat.store
        defer { store.end() }
        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        let shown = try #require(store.headsUp)
        await #expect(throws: ClaudeHeadsUp.DeliveryUnknown.self) { try await store.answerHeadsUp("2", shown: shown) }
        let receipt = try #require(store.headsUpDelivery)
        await chat.pane.show(try ScriptChat.screen(fixture, stamp: chat.stamp, sequence: 11))
        await store.retryDelivery(receipt)
        #expect(store.headsUpDelivery === receipt)
        #expect(receipt.phase == .notDelivered)
        #expect(await chat.pane.keys == [["2"]])
    }

    @Test func aLostWriteReplyKeepsItsChoiceAndOffersAnExplicitRetry() async throws {
        let chat = try ScriptChat("claude-heads-up-52", afterSequence: 10, loseReply: true)
        defer { chat.store.end() }
        chat.store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        let shown = try #require(chat.store.headsUp)
        await #expect(throws: ClaudeHeadsUp.DeliveryUnknown.self) { try await chat.store.answerHeadsUp("0", shown: shown) }
        #expect(chat.store.headsUpDelivery?.phase == .notDelivered)
        #expect(chat.store.headsUpDelivery?.request.selection == shown.offer.options.first { $0.digit == "0" }?.label)
        #expect(await chat.pane.keys == [["0"]])
    }

    @Test(arguments: ["same question", "new question", "same notice", "new notice", "closed"])
    func aRetainedStoreNeverReplaysALostAnswerIntoANewConnection(_ scenario: String) async throws {
        let notice = scenario.hasSuffix("notice")
        let original = notice ? "claude-heads-up-52" : "claude-39-c8-phone-question-titled-rule"
        let chat = try ScriptChat(original, afterSequence: 10, loseReply: true)
        let store = chat.store
        defer { store.end() }
        store.show()
        try await chat.tick()
        if notice {
            let shown = try #require(store.headsUp)
            await #expect(throws: ClaudeHeadsUp.DeliveryUnknown.self) { try await store.answerHeadsUp("2", shown: shown) }
        } else {
            guard case .card(let card) = store.content else { Issue.record("missing original question"); return }
            await store.perform(.choose(ordinal: 1), shownCard: card)
        }
        let old = try #require(notice ? store.headsUpDelivery : store.delivery)
        try #require(old.phase == .notDelivered)
        let firstWrites = await chat.pane.keys
        try #require(firstWrites.count == 1)
        store.cmuxConnectionChanged(false)
        #expect(old.awaitingReconnect)
        await store.retryDelivery(old)
        let prior = chat.stamp.holder
        let stamp = CmuxDialogRead(holder: .init(surfaceID: prior.surfaceID, connectionID: UUID(), pid: prior.pid,
                                                 program: prior.program, start: prior.start), showsLiveRows: true, localWrites: 0)
        let next: String = switch scenario {
        case "new question": "claude-10-c4-focus-next"
        case "new notice": "claude-heads-up-100-short"
        case "closed": "claude-01-ready"
        default: original
        }
        await chat.pane.show(try ScriptChat.screen(next, stamp: stamp, sequence: 1))
        store.cmuxConnectionChanged(true)
        for _ in 0..<4 { try await chat.tick() }
        await store.retryDelivery(old)
        #expect(await chat.pane.keys == firstWrites)
        if scenario.hasPrefix("same") {
            let replacement = try #require(notice ? store.headsUpDelivery : store.delivery)
            #expect(replacement !== old)
            #expect(replacement.phase == .notDelivered)
            #expect(replacement.holder == stamp.holder)
            #expect(replacement.request.selection == old.request.selection)
            await chat.pane.show(try ScriptChat.screen(next, stamp: stamp, sequence: 2))
            await store.retryDelivery(replacement)
            #expect(await chat.pane.keys == firstWrites + firstWrites)
        } else {
            #expect(store.delivery == nil)
            #expect(store.headsUpDelivery == nil)
            switch scenario {
            case "new question":
                guard case .card(let current) = store.content else { Issue.record("missing new question"); return }
                #expect(current.cmuxRead?.holder == stamp.holder)
            case "new notice": #expect(store.headsUp?.run == stamp.holder.connectionID)
            default: #expect(store.content == .none)
            }
        }
    }

    @Test func aNoticeDigitIsRefusedIfTerminalInputArrivesInsideTheWriteLane() async throws {
        let chat = try ScriptChat("claude-heads-up-52", terminalTypesBeforeWrite: true)
        defer { chat.store.end() }
        chat.store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        let shown = try #require(chat.store.headsUp)
        await #expect(throws: (any Error).self) { try await chat.store.answerHeadsUp("2", shown: shown) }
        #expect(await chat.pane.keys.isEmpty)
        #expect(chat.store.headsUpDelivery == nil)
        chat.store.hide()
        #expect(chat.store.headsUp == nil)
    }

    @Test func headsUpRefusesAReplacementAndAnUnanchoredRead() async throws {
        let chat = try ScriptChat("claude-heads-up-52")
        defer { chat.store.end() }
        chat.store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        let shown = try #require(chat.store.headsUp)
        for screen in [try ScriptChat.screen("claude-heads-up-100-short", stamp: chat.stamp),
                       try ScriptChat.screen("claude-heads-up-52", stamp: chat.stamp, live: false),
                       try ScriptChat.screen("claude-heads-up-52", stamp: chat.stamp, writes: 1)] {
            await chat.pane.show(screen)
            await #expect(throws: (any Error).self) { try await chat.store.answerHeadsUp("1", shown: shown) }
        }
        #expect(await chat.pane.keys.isEmpty)
    }

    @Test func aBlockedReportWakesAClearWatchAtTheNextEligibleSecond() async throws {
        let chat = try ScriptChat("claude-01-ready")
        defer { chat.store.end() }
        chat.store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        let question = try ScriptChat.screen("claude-39-c8-phone-question-titled-rule", stamp: chat.stamp)
        await chat.pane.show(question)
        chat.store.update(activity: .blocked)
        #expect(await chat.pane.reads == 1)
        try await chat.tick()
        #expect(await chat.pane.reads == 2)
        guard case .card = chat.store.content else {
            Issue.record("Expected the blocked question immediately on the first live sample")
            return
        }
    }

    @Test func aBlockedWakeDuringAClearReplaySurvivesUntilTheNextEligibleRead() async throws {
        let gate = ScriptedTransportCallGate()
        let chat = try ScriptChat("claude-01-ready", readGate: gate, manuallyTimed: true)
        defer { chat.store.end() }
        chat.store.show()
        await gate.waitForEntry()  // The t=0 replay has already captured the clear screen.
        chat.clock.advance(.milliseconds(100))
        chat.store.update(activity: .blocked)
        let question = try ScriptChat.screen("claude-39-c8-phone-question-titled-rule", stamp: chat.stamp)
        await chat.pane.show(question)
        chat.clock.advance(.milliseconds(100))
        await gate.open()

        try #require(await chat.clock.parks(for: .milliseconds(800)))
        chat.clock.advance(.milliseconds(799))
        #expect(await chat.pane.reads == 1)
        chat.clock.advance(.milliseconds(1))
        try #require(await chat.clock.parks(for: .seconds(1)))
        #expect(await chat.pane.reads == 2)
        guard case .card = chat.store.content else {
            Issue.record("Expected the blocked live question on the first eligible read at t=1s")
            return
        }
    }

    @Test func statusAndTranscriptBurstsDoNotAccelerateVisibleDialogSampling() async throws {
        let stem = "claude-39-c8-phone-question-titled-rule"
        let chat = try ScriptChat(stem, manuallyTimed: true)
        let question = try ScriptChat.screen(stem, stamp: chat.stamp)
        let empty = try ScriptChat.screen("claude-01-ready", stamp: chat.stamp)
        let store = chat.store
        defer { store.end() }
        var transitions: [ContinuousClock.Instant] = []
        store.onVisibleClaudeDialogChange = { _ in transitions.append(chat.clock.clock.now()) }
        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        for frame in 1...200 {
            chat.clock.advance(.milliseconds(50))
            await chat.pane.show(frame < 40 || (120..<160).contains(frame) ? question : empty)
            store.update(activity: [.working, .idle, .blocked][frame % 3])
            store.update(transcript: Self.transcript(), recordEnd: UInt64(frame))
            store.show()
            // The visible timer and a transcript wake can both enter refresh.
            await store.refresh()
        }
        #expect(store.dialogWatchStarts == 1)
        #expect(await chat.pane.reads <= 11) // t = 0...10 inclusive
        #expect(transitions.count >= 2)
        for (before, after) in zip(transitions, transitions.dropFirst()) {
            #expect(after - before >= .seconds(3))
        }
        let before = await chat.pane.reads
        store.hide()
        store.show()
        await store.refresh()
        #expect(await chat.pane.reads == before)
    }

    @Test func aTapReadUsesChatsWorkingDialogConfirmationAndRejectsAnIdleOldPaint() async throws {
        let stem = "claude-39-c8-phone-question-titled-rule"
        let chat = try ScriptChat(stem)
        defer { chat.store.end() }
        let screen = try ScriptChat.screen(stem, stamp: chat.stamp)
        chat.store.update(transcript: Self.transcript(pending: []), recordEnd: 41)
        #expect(!chat.store.offersNotificationCard(on: screen, reported: .working))
        chat.store.update(activity: .idle)
        #expect(!chat.store.offersNotificationCard(on: screen, reported: .idle))
        chat.store.update(activity: .working)
        chat.store.update(transcript: Self.transcript(pending: [chat.poll]), recordEnd: 41)
        #expect(!chat.store.offersNotificationCard(on: screen, reported: .working))
        chat.store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        try await chat.tick()
        try await chat.tick()
        #expect(chat.store.offersNotificationCard(on: screen, reported: .working))
        chat.store.hide()
        #expect(!chat.store.offersNotificationCard(on: screen, reported: .working))
    }

    @Test func aWorkingClaudeViewportShowsTheQuestionForTheTerminalAlone() async throws {
        let chat = try ScriptChat("claude-39-c8-phone-question-titled-rule", live: false)
        defer { chat.store.end() }
        chat.store.show()
        try await chat.tick()
        try await chat.tick()
        #expect(chat.store.content == .unreadable)
        #expect(chat.store.unreadableNote?.contains("Answer in the terminal") == true)
        await chat.store.perform(.choose(ordinal: 1))
        await chat.store.sendKeys(["enter"])
        #expect(await chat.pane.keys.isEmpty)
    }

    @Test(arguments: [false, true])
    func inconclusiveScreensCannotWithdrawOrAnswerAConfirmedQuestion(fromHistory: Bool) async throws {
        let fixture = "claude-39-c8-phone-question-titled-rule"
        let chat = try ScriptChat(fixture)
        defer { chat.store.end() }
        var badges: [UUID?] = []
        chat.store.onVisibleClaudeDialogChange = { badges.append($0) }
        chat.store.show()
        try await chat.tick()
        guard case .card(let saved) = chat.store.content else {
            Issue.record("Expected a confirmed question")
            return
        }

        let ready = try ScriptChat.screen("claude-01-ready", stamp: chat.stamp)
        await chat.pane.show(ready)
        try await chat.tick() // one clean miss
        var undecided = try ScriptChat.screen(fixture, stamp: chat.stamp, live: false)
        if !fromHistory {
            undecided = ScreenFixture.synthetic(Self.genericClaudeRows(title: "Which database?", options: ["A", "B"]))
            try #require(ClaudeDialogParser.parse(undecided).excerpt != nil)
            undecided.cmuxDialogRead = chat.stamp
            undecided.claudeRun = chat.stamp.holder.connectionID
        }
        await chat.pane.show(undecided)
        try await chat.tick()
        try await chat.tick()
        #expect(chat.store.content == .card(saved))
        #expect(badges == [chat.stamp.holder.connectionID])
        await chat.store.perform(.choose(ordinal: 1), shownCard: saved)
        #expect(await chat.pane.keys.isEmpty)
        #expect(chat.store.delivery == nil)
        #expect(chat.store.content == .card(saved))

        await chat.pane.show(ready)
        try await chat.tick()
        #expect(chat.store.content == .card(saved))
        try await chat.tick()
        #expect(chat.store.content == .none)
        #expect(badges == [chat.stamp.holder.connectionID, nil])
    }

    @Test func aDifferentOrFailedReadRestartsTheTwoReadCheck() async throws {
        let chat = try ScriptChat("claude-31-par-second")
        defer { chat.store.end() }
        chat.store.show()
        try await chat.tick()
        let original = chat.store.content
        try #require(original != .none)
        await chat.pane.show(try ScriptChat.screen("claude-14-c4-review", stamp: chat.stamp))
        try await chat.tick()
        #expect(chat.store.content == original)
        await chat.pane.failNextReads(1)
        try await chat.tick()
        try await chat.tick()
        #expect(chat.store.content == original)
        try await chat.tick()
        guard case .card(let review) = chat.store.content else {
            Issue.record("Expected the independently confirmed review page")
            return
        }
        let submit = try #require(review.dialog.options.first { $0.role == .submit })
        await chat.pane.react(to: ["1"], with: try ScreenFixture.screen("claude-01-ready"))
        await chat.store.perform(.choose(ordinal: submit.ordinal), shownCard: review)
        #expect(await chat.pane.keys == [["1"]])
    }

    @Test(arguments: ["different dialog", "different write count", "write in input lane", "different record end",
                      "different session", "viewport", "same live dialog"])
    func theScriptCardRechecksItsDisplayedReadAtTheTap(change: String) async throws {
        let fixture = "claude-02-c1-bash-blocked"
        let chat = try ScriptChat(fixture, terminalTypesBeforeWrite: change == "write in input lane")
        defer { chat.store.end() }
        chat.store.show()
        try await chat.tick()
        try await chat.tick()
        guard case .card(let shown) = chat.store.content else {
            Issue.record("Expected an actionable script card")
            return
        }
        let tapped = try ScriptChat.screen(change == "different dialog" ? "claude-31-par-second" : fixture,
                                           stamp: chat.stamp, live: change != "viewport",
                                           writes: change == "different write count" ? 1 : 0)
        await chat.pane.show(tapped)
        if change == "different record end" { chat.store.readRexRecordEnd = { 42 } }
        if change == "different session" {
            chat.store.displayedInputSessionChanged()
        }
        await chat.pane.react(to: ["1"], with: try ScreenFixture.screen("claude-01-ready"))
        await chat.store.perform(.choose(ordinal: 1), shownCard: shown)
        #expect(await chat.pane.keys == (change == "same live dialog" ? [["1"]] : []))
    }

    @Test(arguments: [false, true], ["long", "huge"])
    func workingChatFindsAnUnrecordedQuestion(transcriptAdvances: Bool, fixture: String) async throws {
        let chat = try ScriptChat("claude-01-ready")
        let store = chat.store
        defer { store.end() }
        store.update(transcript: Self.transcript(), recordEnd: 41)
        store.readRexRequests = { [] }
        await store.refresh()
        #expect(await chat.pane.reads == 0)

        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        #expect(await chat.pane.reads == 1)
        for count in [1, 1, 2, 2, 2, 3] {
            try await chat.tick()
            #expect(await chat.pane.reads == count)
        }

        let grid = try ScreenFixture.cmuxQuestion(fixture)
        var question = grid.chatScreen
        question.cmuxDialogRead = chat.stamp
        question.claudeRun = chat.stamp.holder.connectionID
        await chat.pane.show(question)
        let end: UInt64 = transcriptAdvances ? 42 : 41
        if transcriptAdvances {
            store.update(transcript: Self.transcript(), recordEnd: end)
            #expect(await chat.pane.reads == 3)
            try await chat.tick()
        } else {
            try await chat.tick()
            try await chat.tick()
            #expect(await chat.pane.reads == 3)
            try await chat.tick()
        }
        #expect(await chat.pane.reads == 4)
        #expect(store.content == .none)
        try await chat.tick()
        guard case .card(let card) = store.content else {
            Issue.record("Expected the live question despite an empty list of recorded calls")
            return
        }
        #expect(card.request == nil)
        #expect(card.rexRecordEnd == end)
        store.readRexRecordEnd = { end }
        await chat.pane.react(to: ["1"], with: try ScreenFixture.screen("claude-01-ready"))
        await store.perform(.choose(ordinal: 1), shownCard: card)
        #expect(await chat.pane.keys == [["1"]])

        store.hide()
        let reads = await chat.pane.reads
        store.update(transcript: Self.transcript(), recordEnd: 43)
        chat.clock.advance(.seconds(10))
        await store.refresh()
        #expect(await chat.pane.reads == reads)
    }

    @Test(arguments: ["hide", "suspend", "disconnect", "ready screen", "different question", "failed read", "host idle",
                      "session changed", "answer", "stale viewport"])
    func onlyVisibleConfirmedScriptDialogsReportBlocked(change: String) async throws {
        let fixture = "claude-39-c8-phone-question-titled-rule"
        let chat = try ScriptChat(fixture, live: change != "stale viewport")
        let store = chat.store
        defer { store.end() }
        var reports: [UUID?] = []
        store.onVisibleClaudeDialogChange = { reports.append($0) }
        store.show()
        try #require(await chat.clock.parks(for: .seconds(1)))
        #expect(reports.isEmpty)
        try await chat.tick()
        if change == "stale viewport" {
            #expect(reports.isEmpty)
            return
        }
        let run = chat.stamp.holder.connectionID
        #expect(reports == [run])
        switch change {
        case "hide":
            store.hide()
            let reads = await chat.pane.reads
            chat.clock.advance(.seconds(10))
            await store.refresh()
            #expect(await chat.pane.reads == reads)
        case "suspend": store.suspend()
        case "disconnect": store.cmuxConnectionChanged(false)
        case "host idle":
            store.update(activity: .idle)
            #expect(reports == [run])
            return
        case "session changed": store.displayedInputSessionChanged()
        case "answer":
            guard case .card(let card) = store.content else {
                Issue.record("Expected the visible question")
                return
            }
            // Keep the answered screen painted. The report must clear when
            // its answer leaves, even before Claude repaints it.
            await store.perform(.dismiss, shownCard: card)
            #expect(await chat.pane.keys == [["esc"]])
            await store.refresh()
        case "failed read":
            await chat.pane.failNextReads(1)
            try await chat.tick()
            #expect(reports == [run])
            return
        default:
            let next = change == "ready screen" ? "claude-01-ready" : "claude-14-c4-review"
            await chat.pane.show(try ScriptChat.screen(next, stamp: chat.stamp))
            try await chat.tick()
            #expect(reports == [run])
            try await chat.tick()
            if change == "ready screen" { try await chat.tick() }
            if change == "different question" {
                #expect(reports == [run])
                return
            }
        }
        #expect(reports == [run, nil])
    }

    @Test func tmuxChecksFirstTrustAgainstTheForegroundAfterAWorkingReport() async throws {
        let screen = try ScreenFixture.screen("droid-trust")
        let path = try #require(DroidDialog.parse(screen).dialog?.subject.workspacePath)
        for directory in [path, "/another/project"] {
            var io = BlockedScreenIO.unavailable
            io.checksTrustWithStaleWorkingReport = true
            io.readScreen = { screen }
            io.droidTarget = {
                DroidDialogTarget(scope: "server/%0", pid: "41", start: "birth",
                                  directory: directory, sessionID: nil, transcriptFolder: nil)
            }
            let store = BlockedCardStore(program: .droid, io: io)
            store.update(activity: .working)
            store.update(awaitingSession: true)
            await store.refresh()
            if case .card(let card) = store.content {
                #expect(directory == path && card.dialog.kind == .droidWorkspaceTrust)
            } else {
                #expect(directory != path)
            }
        }
    }

    @Test func aBlockedAgentsDialogShowsAsACardWithItsRequest() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let store = Self.store(.claude, pane: pane)
        store.update(transcript: Self.transcript(pending: [Self.bash("toolu_old", "rm -rf build"), Self.bash("toolu_1", "touch c1.txt")]))
        store.update(activity: .blocked)

        await store.refresh()

        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .claudeBash)
        #expect(card.request?.callID == "toolu_1")
        #expect(store.progress == .ready)
    }

    @Test func aRexAnswerRequiresTheSameUniqueOpenCallAtTheTapAndInTheInputLane() async throws {
        let screen = try ScreenFixture.screen("claude-02-c1-bash-blocked")
        let pane = FakePane(screen)
        let first = Self.bash("toolu_first", "touch c1.txt")
        let next = Self.bash("toolu_next", "touch c1.txt")
        var live = [first]
        let store = Self.store(.claude, pane: pane)
        store.captureSessionCheck = { ("session", { true }) }
        store.readRexRequests = { live }
        store.update(activity: .blocked)
        store.update(transcript: Self.transcript(pending: [first]))
        await store.refresh()
        guard case .card(let firstCard) = store.content else {
            Issue.record("The first pending tool call should have a card.")
            return
        }
        let firstGeneration = store.dialogGeneration

        // The Host has already recorded the next call. The list on screen still shows the first one.
        live = [next]
        await store.perform(.choose(ordinal: 1), shownCard: firstCard)
        #expect(await pane.keys.isEmpty)
        store.update(transcript: Self.transcript(pending: [next], resolved: [first]))
        await store.refresh()
        guard case .card(let nextCard) = store.content else {
            Issue.record("The second open call should have its own card.")
            return
        }
        #expect(nextCard.dialog.fingerprint == firstCard.dialog.fingerprint)
        #expect(store.dialogGeneration != firstGeneration)
        await store.perform(.choose(ordinal: 1), shownCard: firstCard)
        await store.perform(.choose(ordinal: 1))
        #expect(await pane.keys.isEmpty)

        live = [first, next]
        await store.perform(.choose(ordinal: 1), shownCard: nextCard)
        store.update(transcript: Self.transcript(pending: live))
        await store.refresh()
        #expect(store.content == .unreadable)
        #expect(store.unreadableNote != nil)
        await store.press(number: 1)
        await store.sendKeys(["enter"])
        #expect(await pane.keys.isEmpty)

        live = [next]
        store.update(transcript: Self.transcript(pending: live))
        await store.refresh()
        await pane.react(to: ["1"], with: try ScreenFixture.screen("claude-29-c3-after-immediate"))
        await store.perform(.choose(ordinal: 1), shownCard: nextCard)
        #expect(await pane.keys == [["1"]])
    }

    @Test func aRexCodexLiteralExecApprovalRequiresTheWholeCommand() async throws {
        let pane = FakePane(try ScreenFixture.screen("codex-01-x1-exec"))
        let store = Self.store(.codex, pane: pane)
        var request = ChatPendingRequest(
            entryID: ChatEntryID("command"), callID: "call", kind: .command,
            toolName: "exec_command", summary: "touch x1.txt.bak")
        store.captureSessionCheck = { ("session", { true }) }
        store.readRexRequests = { [request] }
        store.update(activity: .blocked)
        store.update(transcript: Self.transcript(pending: [request]))
        await store.refresh()
        #expect(store.content == .unreadable)
        await store.press(number: 1)
        #expect(await pane.keys.isEmpty)

        request.summary = "touch x1.txt"
        store.update(transcript: Self.transcript(pending: [request]))
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected the literal command with its recorded call.")
            return
        }
        #expect(card.request == request)
    }

    @Test func aRexQuestionFormChecksItsRecordedCallBeforeEveryPageAndField() async throws {
        let tui = FakeQuestionTUI(.codex, QuestionFormTests.codexQuestions)
        let io = BlockedScreenIO(readScreen: { await tui.read() }, sendKeys: { await tui.send($0) }, paste: { await tui.paste($0) })
        let store = BlockedCardStore(program: .codex, io: io, clock: ManualClock().clock)
        let original = QuestionFormTests.codexRequest
        var replacement = original
        replacement.callID = "call_next"
        replacement.entryID = ChatEntryID("call_next")
        var reads = 0
        store.captureSessionCheck = { ("session", { true }) }
        store.readRexRequests = {
            reads += 1
            return reads == 1 ? [original] : [replacement]
        }
        store.update(transcript: Self.transcript(pending: [original]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("The question should have a card.")
            return
        }
        _ = try #require(QuestionForm(card: card))
        let answers: [QuestionFormAnswer] = [.option(1), .text("Medium please")]
        await store.submit(answers)
        #expect(await tui.keys.isEmpty)
        await store.submit(answers, shownCard: card)
        #expect(await tui.keys == [["2"]])
        #expect(await tui.pastes.isEmpty)
        #expect(await tui.state != .submitted)
    }

    @Test func aRexAnswerWithALostReceiptCannotBeRepeatedByADoubleTapOrEscape() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let request = Self.bash("toolu_lost", "touch c1.txt")
        let io = BlockedScreenIO(readScreen: { try await pane.read() }, sendKeys: { _ in }, paste: { _ in },
            typeWhileShowing: { typing, verify in
                guard try await verify(pane.read()), case .keys(let keys) = typing else { throw TransportError.cancelled }
                await pane.send(keys)
                throw TransportError.coreMutationOutcomeUnknown
            })
        let clock = ManualClock()
        let store = BlockedCardStore(program: .claude, io: io, clock: clock.clock)
        var session = "first"
        store.captureSessionCheck = { (session, { true }) }
        store.readRexRequests = { [request] }
        store.update(activity: .blocked)
        store.update(transcript: Self.transcript(pending: [request]))
        await store.refresh()
        guard case .card(let displayed) = store.content else {
            Issue.record("The pending tool call should have a card.")
            return
        }

        async let tap: Void = store.perform(.choose(ordinal: 1), shownCard: displayed)
        await store.perform(.choose(ordinal: 1), shownCard: displayed)
        await tap
        #expect(store.progress == .unconfirmed)
        await store.perform(.dismiss, shownCard: displayed)
        await store.sendKeys(["esc"])
        // A transient status change or screen reread must not re-arm the same call.
        store.update(activity: .working)
        store.update(activity: .blocked)
        await store.refresh()
        #expect(store.content == .unreadable)
        await store.perform(.choose(ordinal: 1), shownCard: displayed)
        #expect(await pane.keys == [["1"]])

        // Another conversation may reuse an id. Returning to the first keeps its lost receipt held.
        session = "second"
        store.displayedInputSessionChanged()
        await store.refresh()
        guard case .card = store.content else {
            Issue.record("A separate conversation owns its own call identifiers.")
            return
        }
        session = "first"
        store.displayedInputSessionChanged()
        await store.refresh()
        #expect(store.content == .unreadable)
        #expect(store.unreadRequests.isEmpty)
        session = "second"
        store.displayedInputSessionChanged()
        await pane.show(ScreenFixture.synthetic(["", "redrawing", ""]))
        clock.advance(.seconds(2))
        await store.refresh()
        #expect(store.content == .unreadable)
        #expect(store.unreadRequests == [request])
        await store.sendKeys(["enter"])
        #expect(await pane.keys == [["1"]])
    }

    @Test func anOptionWaitsOutTheGraceThenSendsItsDigitOnce() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        await pane.react(to: ["1"], with: try ScreenFixture.screen("claude-29-c3-after-immediate"))
        let clock = ManualClock()
        let store = Self.store(.claude, pane: pane, clock: clock)
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        #expect(clock.sleeps.first == .milliseconds(150))
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        store.update(activity: .working)
        #expect(store.content == .none)
    }

    @Test func aDialogThatChangedBeforeTheTapGetsNoKeys() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-30-par-first"))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        await pane.show(try ScreenFixture.screen("claude-31-par-second"))

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys.isEmpty)
        #expect(store.notice == "This prompt changed. Check it before answering.")
        guard case .card(let card) = store.content else {
            Issue.record("Expected the new dialog's card, got \(store.content)")
            return
        }
        #expect(card.dialog.subject.command == "touch par-b.txt")
    }

    @Test func aStepTheDialogIgnoresStopsTheKeysAndFallsBackToTheGenericCard() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.amend(ordinal: 4, note: "Skip it"))

        // The first arrow never moved focus, so nothing follows it.
        #expect(await pane.keys == [["down"]])
        #expect(await pane.pastes.isEmpty)
        guard case .generic(let excerpt) = store.content else {
            Issue.record("Expected the generic card, got \(store.content)")
            return
        }
        #expect(excerpt.numbered.count == 4)
        #expect(excerpt.numbered[4] == "No")
        #expect(store.notice?.hasPrefix("The dialog didn't respond") == true)

        // The generic card's buttons still answer it, by digit.
        await pane.react(to: ["4"], with: try ScreenFixture.screen("claude-29-c3-after-immediate"))
        await store.press(number: 4)
        #expect(await pane.keys == [["down"], ["4"]])
        #expect(store.progress == .ready)
    }

    @Test func noEffectKeepsTheAnswersOffWhileTheDialogStaysAndNeverResends() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        #expect(store.progress == .unconfirmed)
        #expect(store.notice == "The Agent hasn't responded yet. Answer in the terminal if it stays.")
        #expect(store.canStop)

        // The same dialog: the key may still land, so a tap sends nothing.
        await store.refresh()
        #expect(store.progress == .unconfirmed)
        await store.perform(.choose(ordinal: 1))
        #expect(await pane.keys == [["1"]])

        // Another screen brings the answers back.
        await pane.show(try ScreenFixture.screen("claude-31-par-second"))
        await store.refresh()
        #expect(store.progress == .ready)
    }

    /// The next dialog can be identical (two `ls` approvals in a row): a
    /// call that waited resolving brings the answers back, one that only
    /// starts waiting does not.
    @Test func anUnconfirmedAnswerIsReleasedOnceAWaitingCallResolves() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let store = Self.store(.claude, pane: pane)
        // A request the dialog doesn't match, as a subagent's dialog has.
        let waiting = Self.bash("toolu_x", "echo other")
        store.update(transcript: Self.transcript(pending: [waiting]))
        store.update(activity: .blocked)
        await store.refresh()
        await store.perform(.choose(ordinal: 1))
        #expect(store.progress == .unconfirmed)

        store.update(transcript: Self.transcript(pending: [waiting, Self.bash("toolu_y", "echo next")]))
        #expect(store.progress == .unconfirmed)
        store.update(transcript: Self.transcript(resolved: [waiting]))
        #expect(store.progress == .ready)
        await store.refresh()
        #expect(store.progress == .ready)
    }

    @Test func stopStillGoesAfterAnAnswerShowedNoEffect() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        await store.perform(.choose(ordinal: 1))
        #expect(store.progress == .unconfirmed)
        await pane.react(to: ["esc"], with: try ScreenFixture.screen("claude-29-c3-after-immediate"))

        await store.perform(.dismiss)

        #expect(await pane.keys == [["1"], ["esc"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
    }

    /// The key may have reached the pane: a read that shows another dialog, or
    /// none, says the failure is no longer about what the card shows.
    @Test(arguments: ["claude-31-par-second", "claude-01-ready"])
    func aKeyPadFailureGivesWayToWhatTheNextReadShows(next: String) async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let after = try ScreenFixture.screen(next)
        let store = BlockedCardStore(
            program: .claude,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { _ in
                    await pane.show(after)
                    throw TransportError.channelFailed(detail: "timed out")
                },
                paste: { await pane.paste($0) }),
            clock: ManualClock().clock)
        store.update(activity: .blocked)
        await store.refresh()

        await store.sendKeys(["enter"])

        #expect(store.notice == nil)
    }

    /// The same dialog still shows, so the failure is about it.
    @Test func aKeyPadFailureStaysOverTheSameDialog() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let store = BlockedCardStore(
            program: .claude,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { _ in throw TransportError.channelFailed(detail: "timed out") },
                paste: { await pane.paste($0) }),
            clock: ManualClock().clock)
        store.update(activity: .blocked)
        await store.refresh()

        await store.sendKeys(["enter"])

        #expect(store.notice?.hasPrefix("Kevin couldn't reach the Agent") == true)
    }

    @Test func aClaudeCardConfirmsByItsCallsResult() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let request = Self.bash("toolu_1", "touch c1.txt")
        let box = StoreBox()
        let store = BlockedCardStore(
            program: .claude,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { keys in
                    await pane.send(keys)
                    // The program records the result; the dialog still shows.
                    await MainActor.run {
                        box.store?.update(transcript: Self.transcript(resolved: [request]))
                    }
                },
                paste: { await pane.paste($0) }),
            clock: ManualClock().clock)
        box.store = store
        store.update(transcript: Self.transcript(pending: [request]))
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
    }

    @Test func aCodexDeclineHandsTheTurnToTheComposer() async throws {
        let pane = FakePane(try ScreenFixture.screen("codex-01-x1-exec"))
        await pane.react(to: ["3"], with: try ScreenFixture.screen("codex-00-ready"))
        let store = Self.store(.codex, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 3))

        #expect(await pane.keys == [["3"]])
        #expect(store.composerFocusRequest == 1)
        #expect(store.progress == .ready)
    }

    /// herdr can report Blocked a moment after a decline removed the dialog.
    /// The Composer comes back with the answer's read, not with herdr's next
    /// status, so the focus the answer asks for lands on it. The next Blocked,
    /// or another dialog on screen, takes its place again.
    @Test func aDeclineGivesTheComposerBackWhileHerdrStillReportsBlocked() async throws {
        let exec = try ScreenFixture.screen("codex-01-x1-exec")
        let ready = try ScreenFixture.screen("codex-00-ready")
        let pane = FakePane(exec)
        await pane.react(to: ["3"], with: ready)
        let store = Self.store(.codex, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        #expect(store.replacesComposer)

        await store.perform(.choose(ordinal: 3))

        #expect(store.content == .none)
        #expect(store.composerFocusRequest == 1)
        #expect(!store.replacesComposer)

        // Another dialog while herdr never left Blocked shows its card, and
        // once it goes the place is Chat's reading again.
        await pane.show(exec)
        await store.refresh()
        #expect(store.replacesComposer)
        await pane.show(ready)
        await store.refresh()
        #expect(store.content == .none)
        #expect(store.replacesComposer)

        await pane.show(exec)
        await store.refresh()
        await pane.react(to: ["3"], with: ready)
        await store.perform(.choose(ordinal: 3))
        #expect(store.composerFocusRequest == 2)
        #expect(!store.replacesComposer)
        store.update(activity: .working)
        store.update(activity: .blocked)
        #expect(store.replacesComposer)
    }

    @Test func anApprovalReleasesComposerImmediatelyWhileHerdrStillReportsBlocked() async throws {
        let prompt = try ScreenFixture.screen("claude-02-c1-bash-blocked")
        let cleared = try ScreenFixture.screen("claude-29-c3-after-immediate")
        let pane = FakePane(prompt)
        await pane.react(to: ["1"], with: cleared)
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        #expect(store.replacesComposer)

        await store.perform(.choose(ordinal: 1))

        #expect(store.content == .none)
        #expect(!store.replacesComposer)
        #expect(store.composerFocusRequest == 0)

        // Stay released even if herdr keeps reporting Blocked past quiet window.
        await store.refresh()
        #expect(store.content == .none)
        #expect(!store.replacesComposer)

        // A follow-up prompt still surfaces immediately.
        await pane.show(prompt)
        await store.refresh()
        #expect(store.replacesComposer)
    }

    @Test func sentDeliveryPollsAtFastCadenceAndClearsWithoutWaitingForWatchInterval() async throws {
        actor DelayedClearPane {
            let connection = UUID()
            let prompt: ANSIScreen
            let cleared: ANSIScreen
            var sequence = 1
            var writes = 0
            var postWriteReads = 0

            init(prompt: ANSIScreen, cleared: ANSIScreen) {
                self.prompt = prompt
                self.cleared = cleared
            }

            func read() -> ANSIScreen {
                sequence += 1
                var screen: ANSIScreen
                if writes > 0 {
                    postWriteReads += 1
                    // First immediate 0 ms read still shows the prompt; the fast poll clears it.
                    screen = postWriteReads >= 2 ? cleared : prompt
                } else {
                    screen = prompt
                }
                screen.cmuxFrame = CmuxAnswerFence(
                    connection: connection, pane: "pane", attachment: 1, sequence: sequence)
                return screen
            }

            func recordWrite() -> CmuxAnswerFence {
                writes += 1
                sequence += 1
                return CmuxAnswerFence(
                    connection: connection, pane: "pane", attachment: 1, sequence: sequence)
            }
        }

        let prompt = try ScreenFixture.screen("agy-41-ask-question-single-120x40")
        let cleared = ScreenFixture.synthetic(["Ready", "> "])
        let pane = DelayedClearPane(prompt: prompt, cleared: cleared)
        var io = BlockedScreenIO(
            readScreen: { await pane.read() },
            sendKeys: { _ in },
            paste: { _ in })
        io.writeAnswer = { _, _, _ in
            await pane.recordWrite()
        }
        let store = BlockedCardStore(
            program: .agy,
            io: io,
            timing: BlockedCardStore.Timing(
                watchInterval: .seconds(10),
                deliveryPollInterval: .milliseconds(25),
                grace: .zero))
        defer { store.end() }

        store.update(activity: .blocked)
        store.show()
        // Wait for initial watch read to surface the prompt.
        for _ in 0..<100 where store.content == .none {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .card = store.content else {
            Issue.record("Expected prompt card before acting, got \(store.content)")
            return
        }

        let started = ContinuousClock.now
        await store.perform(.choose(ordinal: 1))
        for _ in 0..<100 where store.replacesComposer {
            try await Task.sleep(for: .milliseconds(10))
        }
        let elapsed = ContinuousClock.now - started

        #expect(!store.replacesComposer)
        #expect(store.content == .none)
        #expect(elapsed < .seconds(2))
    }

    @Test func answersTheTranscriptCantShowAreKeptOnceTheyTakeEffect() async throws {
        let request = Self.bash("toolu_1", "touch c1.txt")
        for (action, keys, expected) in [
            (DialogAction.choose(ordinal: 1), ["1"], ChatToolActivity.CardAnswer?.some(.allowed)),
            (.dismiss, ["esc"], .stopped),
            // The transcript records a decline itself.
            (.choose(ordinal: 4), ["4"], nil),
        ] {
            let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
            await pane.react(to: keys, with: try ScreenFixture.screen("claude-29-c3-after-immediate"))
            let store = Self.store(.claude, pane: pane)
            store.update(transcript: Self.transcript(pending: [request]))
            store.update(activity: .blocked)
            await store.refresh()

            await store.perform(action)

            #expect(await pane.keys == [keys])
            #expect(store.history.calls["toolu_1"] == expected, "\(action)")
        }
    }

    @Test func aPlanKeepsOnlyTheCardsStopSinceClaudeRecordsItsApproval() async throws {
        let request = ChatPendingRequest(
            entryID: ChatEntryID("plan"), callID: "toolu_plan", kind: .other, toolName: "ExitPlanMode", summary: "Plan")
        for (action, expected) in [
            (DialogAction.choose(ordinal: 1), ChatToolActivity.CardAnswer?.none),
            (.dismiss, .stopped),
        ] {
            let pane = FakePane(try ScreenFixture.screen("claude-16-c6-exitplan-1"))
            await pane.react(to: action == .dismiss ? ["esc"] : ["1"], with: try ScreenFixture.screen("claude-29-c3-after-immediate"))
            let store = Self.store(.claude, pane: pane)
            store.update(transcript: Self.transcript(pending: [request]))
            store.update(activity: .blocked)
            await store.refresh()
            guard case .card(let card) = store.content else {
                Issue.record("Expected a plan card, got \(store.content)")
                return
            }
            #expect(card.dialog.kind == .claudePlan)

            await store.perform(action)

            #expect(store.progress == .ready, "\(action)")
            #expect(store.history.calls["toolu_plan"] == expected, "\(action)")
        }
    }

    @Test func anAnswerThatShowedNoEffectIsNotKept() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let store = Self.store(.claude, pane: pane)
        store.update(transcript: Self.transcript(pending: [Self.bash("toolu_1", "touch c1.txt")]))
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(store.progress == .unconfirmed)
        #expect(store.history.isEmpty)
    }

    @Test func aCodexAsynchronousAnswerIsQueuedUnderItsQuestion() async throws {
        let pane = FakePane(try ScreenFixture.screen("codex-09-x4-expanded"))
        await pane.react(to: ["1"], with: try ScreenFixture.screen("codex-10-x4-after-digit"))
        let store = Self.store(.codex, pane: pane)
        let request = ChatPendingRequest(
            entryID: ChatEntryID("item-1"), callID: "item-1", kind: .question, toolName: "request_user_input_async",
            summary: "Pick a fruit",
            questions: [ChatQuestion(id: "item-1:0", text: "Pick a fruit"), ChatQuestion(id: "item-1:1", text: "Pick a drink")])
        store.update(transcript: ChatTranscript(entries: [], pendingRequests: [request]))
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        #expect(store.history.queuedAnswers == ["item-1:0": "Apple"])
        #expect(store.history.calls.isEmpty)
    }

    /// Codex 0.162.1 delivers an asynchronous answer to a waiting tool call
    /// at once and draws no queued-messages notice: the next question
    /// replacing the answered one confirms the answer.
    @Test func aCodexAsynchronousAnswerWithoutTheNoticeConfirmsWhenTheQuestionLeaves() async throws {
        let pane = FakePane(try ScreenFixture.screen("codex-09-x4-expanded"))
        let notice = ["Messages to be submitted after next tool call", "↳ > Pick a fruit", "    Apple"]
        let delivered = try ScreenFixture.text("codex-10-x4-after-digit").components(separatedBy: "\r\n")
            .filter { row in !notice.contains { ANSIScreenDecoder.decode(row).rows.first?.text.contains($0) == true } }
        await pane.react(to: ["1"], with: ScreenFixture.synthetic(delivered))
        let store = Self.store(.codex, pane: pane)
        let request = ChatPendingRequest(
            entryID: ChatEntryID("item-1"), callID: "item-1", kind: .question, toolName: "request_user_input_async",
            summary: "Pick a fruit",
            questions: [ChatQuestion(id: "item-1:0", text: "Pick a fruit"), ChatQuestion(id: "item-1:1", text: "Pick a drink")])
        store.update(transcript: ChatTranscript(entries: [], pendingRequests: [request]))
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.history.queuedAnswers == ["item-1:0": "Apple"])
        guard case .card(let card) = store.content else {
            Issue.record("Expected the next question's card, got \(store.content)")
            return
        }
        #expect(card.dialog.title == "Pick a drink")
    }

    @Test func oneActionAtATime() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        await pane.react(to: ["1"], with: try ScreenFixture.screen("claude-29-c3-after-immediate"))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()

        async let first: Void = store.perform(.choose(ordinal: 1))
        async let second: Void = store.perform(.choose(ordinal: 1))
        _ = await (first, second)

        #expect(await pane.keys == [["1"]])
    }

    @Test func aScreenWithNoDialogWhileBlockedSaysSoOnlyAfterAMoment() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-01-ready"))
        let clock = ManualClock()
        let store = Self.store(.claude, pane: pane, clock: clock)
        store.update(activity: .blocked)

        // When Claude's live composer is visible, stale `blocked` status does
        // not raise a bogus unreadable-dialog alert.
        await store.refresh()
        #expect(store.content == .none)
        clock.advance(.seconds(2))
        await store.refresh()
        #expect(store.content == .none)

        store.update(activity: .idle)
        #expect(store.content == .none)
        await store.refresh()
        #expect(store.content == .none)
    }

    /// Blocked with no dialog on screen, these programs' cards keep their
    /// sentence, even after a failed turn, and send no key.
    @Test(arguments: [ChatProgram.codex, .pi, .omp])
    func otherProgramsSayNoReasonAndTakeNoKey(program: ChatProgram) async throws {
        let idle: [ChatProgram: String] = [
            .codex: "codex-00-ready", .pi: "pi-06-empty-editor-119",
            .omp: "omp-08-empty-120-after-first",
        ]
        let pane = FakePane(try ScreenFixture.screen(try #require(idle[program])))
        let clock = ManualClock()
        let store = Self.store(program, pane: pane, clock: clock)
        store.update(transcript: Self.failedTurn("Provider error: connection refused"))
        store.update(activity: .blocked)
        clock.advance(.seconds(2))

        await store.refresh()

        #expect(store.content == .unreadable)
        #expect(store.unreadableNote == nil)
        await store.sendKeys(["enter"])
        #expect(await pane.keys.isEmpty)
    }

    @Test func anAnsweredDialogLeavesNothingBehindWhileBlockedLingers() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        await pane.react(to: ["1"], with: try ScreenFixture.screen("claude-29-c3-after-immediate"))
        let clock = ManualClock()
        let store = Self.store(.claude, pane: pane, clock: clock)
        store.update(activity: .blocked)
        clock.advance(.seconds(5))
        await store.refresh()

        await store.perform(.choose(ordinal: 1))
        await store.refresh()

        #expect(store.content == .none)
    }

    /// herdr reports Claude idle on its question review page and on a
    /// question with previews; the open call keeps the card reading.
    @Test func anIdleClaudeWithAnOpenQuestionStillShowsItsDialog() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-14-c4-review"))
        let store = Self.store(.claude, pane: pane)
        store.update(transcript: Self.transcript(pending: [Self.question("toolu_q")]))
        store.update(activity: .blocked)
        await store.refresh()
        store.update(activity: .idle)
        guard case .card(let review) = store.content else {
            Issue.record("Expected the review card to stay, got \(store.content)")
            return
        }
        #expect(review.dialog.kind == .claudeQuestionReview)

        // A relaunch: the review was reached while Chat wasn't watching.
        let relaunched = Self.store(.claude, pane: pane)
        relaunched.update(activity: .idle)
        relaunched.update(transcript: Self.transcript(pending: [Self.question("toolu_q")]))
        await relaunched.refresh()
        guard case .card(let card) = relaunched.content else {
            Issue.record("Expected the review card, got \(relaunched.content)")
            return
        }
        #expect(card.dialog.kind == .claudeQuestionReview)
        #expect(card.request?.callID == "toolu_q")

        await pane.show(try ScreenFixture.screen("claude-42-c8-phone-question-previews"))
        await relaunched.refresh()
        guard case .card(let previews) = relaunched.content else {
            Issue.record("Expected the question's card, got \(relaunched.content)")
            return
        }
        #expect(previews.dialog.subject.showsPreviews)

        // The dialog leaving the screen ends it, as its call's result says.
        relaunched.update(transcript: Self.transcript(resolved: [Self.question("toolu_q")]))
        await pane.show(try ScreenFixture.screen("claude-01-ready"))
        await relaunched.refresh()
        #expect(relaunched.content == .none)
    }

    /// herdr 0.9.5 reports Claude Code 2.1.330 idle on a question with
    /// previews once its footer wraps, and Claude Code 2.1.330 writes a
    /// call only once it is answered, so no open call says to read.
    @Test func anIdleClaudeIsReadOnceAndOnWhileADialogShows() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-01-ready"))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .idle)

        await store.refresh()
        await store.refresh()

        #expect(store.content == .none)
        #expect(await pane.reads == 1)

        let asking = FakePane(try ScreenFixture.screen("claude-42-c8-phone-question-previews"))
        let shown = Self.store(.claude, pane: asking)
        shown.update(activity: .idle)
        await shown.refresh()
        await shown.refresh()
        guard case .card(let card) = shown.content else {
            Issue.record("Expected the question's card, got \(shown.content)")
            return
        }
        #expect(card.dialog.subject.showsPreviews)
        #expect(await asking.reads == 2)

        // Only Claude's idle screen reads: herdr reports the others.
        let codex = Self.store(.codex, pane: pane)
        codex.update(transcript: Self.transcript(pending: [Self.question("toolu_q")]))
        codex.update(activity: .idle)
        await codex.refresh()
        #expect(codex.content == .none)
        #expect(await pane.reads == 1)
    }

    /// herdr 0.9.5 reports Codex's trust screen Idle once its question
    /// wraps, as on the phone's grid, and Codex reports no session before
    /// its first prompt.
    @Test func anIdleCodexAwaitingItsSessionShowsOnlyTheTrustScreen() async throws {
        let pane = FakePane(try ScreenFixture.screen("codex-22-x8-phone-trust-focus-quit"))
        let store = Self.store(.codex, pane: pane)
        store.update(activity: .idle)
        store.update(awaitingSession: true)

        await store.refresh()

        guard case .card(let card) = store.content else {
            Issue.record("Expected the trust card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .codexWorkspaceTrust)

        // Nothing else on an idle Codex's screen is a prompt to answer.
        for stem in ["codex-00-ready", "codex-01-x1-exec", "codex-15-x6-mcp-tool-list"] {
            await pane.show(try ScreenFixture.screen(stem))
            await store.refresh()
            #expect(store.content == .none, "\(stem)")
        }

        // Once Codex reports its session, an idle Codex isn't read.
        await pane.show(try ScreenFixture.screen("codex-22-x8-phone-trust-focus-quit"))
        await store.refresh()
        store.update(awaitingSession: false)
        #expect(store.content == .none)
        let reads = await pane.reads
        await store.refresh()
        #expect(await pane.reads == reads)
    }

    @Test func trustingAnIdleCodexWaitsForTheScreenToChange() async throws {
        let pane = FakePane(try ScreenFixture.screen("codex-22-x8-phone-trust-focus-quit"))
        await pane.react(to: ["up"], with: try ScreenFixture.screen("codex-21-x8-phone-trust"))
        let store = Self.store(.codex, pane: pane)
        store.update(activity: .idle)
        store.update(awaitingSession: true)
        await store.refresh()

        // Enter has not taken yet: the idle status alone confirms nothing.
        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["up"], ["enter"]])
        #expect(store.progress == .unconfirmed)

        await pane.react(to: ["enter"], with: try ScreenFixture.screen("codex-00-ready"))
        let retry = Self.store(.codex, pane: pane)
        retry.update(activity: .idle)
        retry.update(awaitingSession: true)
        await retry.refresh()

        await retry.perform(.choose(ordinal: 1))

        #expect(await pane.keys.suffix(1) == [["enter"]])
        #expect(retry.progress == .ready)
        #expect(retry.notice == nil)
        #expect(retry.content == .none)
    }

    @Test func aNewDialogUnfoldsACollapsedCard() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-30-par-first"))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        store.isCollapsed = true

        await store.refresh()
        #expect(store.isCollapsed)
        await pane.show(try ScreenFixture.screen("claude-31-par-second"))
        await store.refresh()
        #expect(!store.isCollapsed)
    }

    /// The dialog changed after the card read it, on a Host whose write
    /// checks no screen itself.
    @Test(arguments: ["Which theme?", nil])
    func aKeyPadKeyPressesNothingOnceTheScreenMovedOn(next: String?) async throws {
        let pane = FakePane(
            ScreenFixture.synthetic(Self.genericClaudeRows(title: "Which database?", options: ["A", "B"])))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        guard case .generic = store.content else {
            Issue.record("Expected the generic card, got \(store.content)")
            return
        }
        if let next {
            await pane.show(ScreenFixture.synthetic(Self.genericClaudeRows(title: next, options: ["A", "B"])))
        } else {
            await pane.show(try ScreenFixture.screen("claude-01-ready"))
        }

        await store.sendKeys(["enter"])

        #expect(await pane.keys.isEmpty)
        #expect(store.notice == BlockedCardStore.changedMessage)
    }

    /// The store has read the next prompt, and the user taps the generic
    /// card still drawn for the last one.
    @Test(arguments: [false, true], [false, true])
    func aGenericCardsButtonsAndKeysAnswerOnlyItsPrompt(nextIsApproval: Bool, usesKeyPad: Bool) async throws {
        let pane = FakePane(
            ScreenFixture.synthetic(Self.genericClaudeRows(title: "Which database?", options: ["A", "B"])))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        guard case .generic(let drawn) = store.content else {
            Issue.record("Expected the generic card, got \(store.content)")
            return
        }
        func tap(on dialog: DialogFingerprint) async {
            if usesKeyPad { await store.sendKeys(["enter"], on: dialog) } else { await store.press(number: 1, on: dialog) }
        }
        await pane.show(
            nextIsApproval
                ? try ScreenFixture.screen("claude-02-c1-bash-blocked")
                : ScreenFixture.synthetic(Self.genericClaudeRows(title: "Which theme?", options: ["A", "B"])))
        await store.refresh()

        await tap(on: drawn.fingerprint)

        #expect(await pane.keys.isEmpty)
        #expect(store.notice == BlockedCardStore.changedMessage)
        guard case .generic(let next) = store.content else {
            #expect(nextIsApproval)
            return
        }
        await tap(on: next.fingerprint)
        #expect(await pane.keys == [usesKeyPad ? ["enter"] : ["1"]])
    }

    @Test func keyPadKeysGoAsTheyAre() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        await pane.react(to: ["down"], with: try ScreenFixture.screen("claude-03-c1-focus-no"))
        let store = Self.store(.claude, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()

        await store.sendKeys(["down"])

        #expect(await pane.keys == [["down"]])
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.focus.focusedOrdinal == 4)
    }

    // MARK: Oh My Pi

    /// OMP ignores ctrl+q for 500 ms after drawing the approval, so the key
    /// waits until 650 ms after the panel first showed, and goes once.
    @Test func anOMPApprovalWaitsOutTheArmBeforeCtrlQ() async throws {
        let pane = FakePane(try ScreenFixture.screen("omp-24-approval-a-dialog"))
        await pane.react(to: ["ctrl+q"], with: try ScreenFixture.screen("omp-09-tool-working-3s"))
        let clock = ManualClock()
        let store = Self.store(.omp, pane: pane, clock: clock)
        let request = Self.ompBash("call_1|fc_1", "echo approved-2")
        store.update(transcript: Self.transcript(pending: [request]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .ompApproval)
        #expect(card.request?.callID == "call_1|fc_1")
        clock.advance(.milliseconds(100))

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["ctrl+q"]])
        // Seen at t0, tapped at t0 + 100 ms: the key went at t0 + 650 ms.
        #expect(clock.sleeps == [.milliseconds(550)])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.history.calls["call_1|fc_1"] == .allowed)
    }

    @Test func anOMPApprovalSeenLongAgoSendsAtOnce() async throws {
        let pane = FakePane(try ScreenFixture.screen("omp-24-approval-a-dialog"))
        await pane.react(to: ["ctrl+q"], with: try ScreenFixture.screen("omp-09-tool-working-3s"))
        let clock = ManualClock()
        let store = Self.store(.omp, pane: pane, clock: clock)
        store.update(activity: .blocked)
        await store.refresh()
        clock.advance(.seconds(2))

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["ctrl+q"]])
        #expect(clock.sleeps.isEmpty)
        #expect(store.progress == .ready)
    }

    /// Esc denies the call and OMP goes on; the transcript records the
    /// denial, so the card keeps nothing.
    @Test func anOMPDenyIsEscAndNotKeptAsAStop() async throws {
        let request = Self.ompBash("call_1|fc_1", "echo approved-2")
        for action in [DialogAction.dismiss, .choose(ordinal: 2)] {
            let pane = FakePane(try ScreenFixture.screen("omp-24-approval-a-dialog"))
            await pane.react(to: ["esc"], with: try ScreenFixture.screen("omp-24-approval-e-enter-deny-and-send"))
            let store = Self.store(.omp, pane: pane)
            store.update(transcript: Self.transcript(pending: [request]))
            store.update(activity: .blocked)
            await store.refresh()

            await store.perform(action)

            #expect(await pane.keys == [["esc"]], "\(action)")
            #expect(store.progress == .ready, "\(action)")
            #expect(store.composerFocusRequest == 0, "\(action)")
            #expect(store.history.isEmpty, "\(action)")
        }
    }

    /// Oh My Pi 18.12's session approval: ↓ to its row once the arm has
    /// passed, the pointer checked there, then Enter.
    @Test func anOMPSessionApprovalMovesToItsRowThenPressesEnter() async throws {
        let pane = FakePane(try ScreenFixture.screen("omp-36-approval-edit-18-12"))
        await pane.react(to: ["down"], with: try ScreenFixture.screen("omp-37-approval-session-a-after-down"))
        await pane.react(to: ["enter"], with: try ScreenFixture.screen("omp-09-tool-working-3s"))
        let clock = ManualClock()
        let store = Self.store(.omp, pane: pane, clock: clock)
        let request = ChatPendingRequest(
            entryID: ChatEntryID("call_e|fc_e"), callID: "call_e|fc_e", kind: .fileEdit, toolName: "edit",
            summary: "notes.txt")
        store.update(transcript: Self.transcript(pending: [request]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.option(2)?.label == "Approve edit for this session")
        #expect(card.request?.callID == "call_e|fc_e")

        await store.perform(.choose(ordinal: 2))

        #expect(await pane.keys == [["down"], ["enter"]])
        #expect(clock.sleeps.first == .milliseconds(650))
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.history.calls["call_e|fc_e"] == .allowed)
    }

    /// A ↓ that does not move the pointer stops the answer before Enter.
    @Test func anOMPSessionApprovalStopsWhenThePointerDoesNotMove() async throws {
        let pane = FakePane(try ScreenFixture.screen("omp-36-approval-edit-18-12"))
        let store = Self.store(.omp, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 2))

        #expect(await pane.keys == [["down"]])
        #expect(
            store.notice
                == "The dialog didn't respond the way Kevin expected, so it stopped. Finish here or in the terminal.")
        guard case .generic = store.content else {
            Issue.record("Expected the generic card, got \(store.content)")
            return
        }
    }

    @Test func anOMPPanelHeelerDoesNotKnowGetsTheGenericCardWithoutDigits() async throws {
        let pane = FakePane(try ScreenFixture.screen("omp-31-plan-review"))
        let store = Self.store(.omp, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()

        guard case .generic(let excerpt) = store.content else {
            Issue.record("Expected the generic card, got \(store.content)")
            return
        }
        #expect(excerpt.numbered.isEmpty)
        await store.press(number: 2)
        #expect(await pane.keys.isEmpty)
    }

    /// The program keeps drawing the question after Enter; the ask's result
    /// in the transcript confirms the answer.
    @Test func anOMPQuestionConfirmsByTheAskResult() async throws {
        let tui = FakeQuestionTUI(.omp, [Self.fruit])
        await tui.ignore("enter")
        let request = Self.ompAsk("call_a|fc_a", [Self.fruit])
        let box = StoreBox()
        let store = BlockedCardStore(
            program: .omp,
            io: BlockedScreenIO(
                readScreen: { await tui.read() },
                sendKeys: { keys in
                    await tui.send(keys)
                    guard keys == ["enter"] else { return }
                    await MainActor.run { box.store?.update(transcript: Self.transcript(resolved: [request])) }
                },
                paste: { await tui.paste($0) }),
            clock: ManualClock().clock)
        box.store = store
        store.update(transcript: Self.transcript(pending: [request]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .ompQuestion)
        #expect(card.request?.callID == "call_a|fc_a")

        await store.perform(.choose(ordinal: 2))

        #expect(await tui.keys == [["down"], ["enter"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
    }

    /// Each page is its own card: Enter answers it and turns to the next,
    /// and the review's Submit sends the answers.
    @Test func anOMPTwoQuestionAskAnswersEachPageThenSubmits() async throws {
        let questions = [Self.fruit, FakeQuestionTUI.Question(header: "size", text: "Pick a size", options: ["small", "large"])]
        let tui = FakeQuestionTUI(.omp, questions)
        let store = Self.store(tui)
        store.update(transcript: Self.transcript(pending: [Self.ompAsk("call_b", questions)]))
        store.update(activity: .blocked)
        await store.refresh()

        for (progress, ordinal) in [("fruit", 2), ("size", 1), ("Review answers", 1)] {
            guard case .card(let card) = store.content else {
                Issue.record("Expected a card on \(progress), got \(store.content)")
                return
            }
            #expect(card.dialog.progress == progress)
            #expect(card.request?.callID == "call_b", "\(progress)")
            await store.perform(.choose(ordinal: ordinal))
            #expect(store.progress == .ready, "\(progress)")
            #expect(store.notice == nil, "\(progress)")
        }

        #expect(await tui.keys == [["down"], ["enter"], ["enter"], ["enter"]])
        #expect(await tui.answers == ["pear", "small"])
        #expect(await tui.state == .submitted)
        #expect(store.content == .none)
    }

    @Test func anOMPHTMLFormDismissSendsEscWaitsForFocusReleaseThenSendsSecondEsc() async throws {
        let initial = try ScreenFixture.screen("omp-38-html-form-radio-a-dialog")
        let afterEsc1 = try ScreenFixture.screen("omp-38-html-form-radio-c-after-esc")
        let cancelled = try ScreenFixture.screen("omp-38-html-form-radio-h-cancelled")
        let pane = FakePane(initial)
        let store = BlockedCardStore(
            program: .omp,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { keys in
                    let count = await pane.keys.count
                    await pane.send(keys)
                    if keys == ["esc"] {
                        await pane.show(count == 0 ? afterEsc1 : cancelled)
                    }
                },
                paste: { await pane.paste($0) }),
            clock: ManualClock().clock)
        let request = Self.ompAsk(
            "call_ask_1",
            [FakeQuestionTUI.Question(header: "", text: "Teste: qual opção você escolhe?", options: ["Opção A", "Opção B", "Opção C"])])
        store.update(transcript: Self.transcript(pending: [request]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected an answerable OMP HTML form card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .ompQuestion)
        #expect(card.dialog.subject.escReleasesFocus)
        #expect(card.request?.callID == "call_ask_1")

        await store.perform(.dismiss)

        #expect(await pane.keys == [["esc"], ["esc"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.content == .none)
    }

    @Test func anOpenOMPAskReadsAndAnswersEvenWhenHostReportsWorking() async throws {
        let initial = try ScreenFixture.screen("omp-38-html-form-radio-a-dialog")
        let moved = try ScreenFixture.screen("omp-38-html-form-radio-b-after-down")
        let done = try ScreenFixture.screen("omp-38-html-form-radio-h-cancelled")
        let pane = FakePane(initial)
        let store = BlockedCardStore(
            program: .omp,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { keys in
                    await pane.send(keys)
                    if keys == ["down"] {
                        await pane.show(moved)
                    } else if keys == ["enter"] {
                        await pane.show(done)
                    }
                },
                paste: { await pane.paste($0) }),
            clock: ManualClock().clock)
        let request = Self.ompAsk(
            "call_ask_working",
            [FakeQuestionTUI.Question(header: "", text: "Teste: qual opção você escolhe?", options: ["Opção A", "Opção B", "Opção C"])])
        store.update(transcript: Self.transcript(pending: [request]))
        store.update(activity: .working)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected an OMP question card while activity is working, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .ompQuestion)
        #expect(card.request?.callID == "call_ask_working")

        await store.perform(.choose(ordinal: 2))

        #expect(await pane.keys == [["down"], ["enter"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.content == .none)
    }

    @Test func anOMPHTMLFormSelectClosesOpenOverlayStepsRightAndSubmits() async throws {
        let open = try ScreenFixture.screen("omp-43-html-form-select-c-open")
        let closed = try ScreenFixture.screen("omp-43-html-form-select-a-closed")
        let stepped = try ScreenFixture.screen("omp-43-html-form-select-d-after-right")
        let done = try ScreenFixture.screen("omp-38-html-form-radio-h-cancelled")
        let pane = FakePane(open)
        let store = BlockedCardStore(
            program: .omp,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { keys in
                    await pane.send(keys)
                    if keys == ["esc"] {
                        await pane.show(closed)
                    } else if keys == ["right"] {
                        await pane.show(stepped)
                    } else if keys == ["enter"] {
                        await pane.show(done)
                    }
                },
                paste: { await pane.paste($0) }),
            clock: ManualClock().clock)
        let request = Self.ompAsk(
            "call_sel_1",
            [
                FakeQuestionTUI.Question(
                    header: "Region", text: "Deployment region",
                    options: ["US East", "EU West", "Asia Pacific", "US West"])
            ])
        store.update(transcript: Self.transcript(pending: [request]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected an OMP select card, got \(store.content)")
            return
        }
        #expect(card.dialog.focus.dropdownOpen)
        #expect(card.request?.callID == "call_sel_1")

        await store.perform(.choose(ordinal: 2))

        #expect(await pane.keys == [["esc"], ["right"], ["enter"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.content == .none)
    }

    @Test func anOMPHTMLFormTextareaPastesMultilineTextAndSubmits() async throws {
        let empty = try ScreenFixture.screen("omp-46-html-form-textarea-a-empty")
        let filled = try ScreenFixture.screen("omp-46-html-form-textarea-c-multiline")
        let done = try ScreenFixture.screen("omp-38-html-form-radio-h-cancelled")
        let pane = FakePane(empty)
        let store = BlockedCardStore(
            program: .omp,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { keys in
                    await pane.send(keys)
                    if keys == ["enter"] {
                        await pane.show(done)
                    }
                },
                paste: { text in
                    await pane.paste(text)
                    await pane.show(filled)
                }),
            clock: ManualClock().clock)
        let request = Self.ompAsk(
            "call_ta_1",
            [FakeQuestionTUI.Question(header: "Notes", text: "Release notes", options: [])])
        store.update(transcript: Self.transcript(pending: [request]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected an OMP textarea card, got \(store.content)")
            return
        }
        #expect(
            card.dialog.subject.ompFieldKind
                == .text(isMultiline: true, isNumber: false, isRequired: true, rangeHint: nil, error: nil))

        await store.perform(.respond(ordinal: 1, text: "First line\r\nSecond line\r\nThird line"))

        #expect(await pane.pastes == ["First line\nSecond line\nThird line"])
        #expect(await pane.keys == [["enter"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.content == .none)
    }

    private static let ompFeaturesAsk = ompAsk(
        "call_note_cb",
        [
            FakeQuestionTUI.Question(
                header: "features", text: "Which features do you want?",
                options: ["Auth & SSO", "Audit logs", "Webhooks"], isMultiSelect: true)
        ])

    @Test func anOMPOptionNoteOpensAndSavesFromTheCardWithoutAnswering() async throws {
        let noted = try ScreenFixture.screen("omp-49-html-form-note-d-checkbox-noted")
        let pane = FakePane(noted)
        await pane.react(to: ["n"], with: try ScreenFixture.screen("omp-49-html-form-note-e-checkbox-edit-open"))
        await pane.react(to: ["ctrl+u"], with: try ScreenFixture.screen("omp-49-html-form-note-c-checkbox-open"))
        let edited = try ScreenFixture.text("omp-49-html-form-note-e-checkbox-edit-open")
            .replacingOccurrences(of: "audit draft", with: "audit only ")
        await pane.react(toPaste: "audit only", with: ANSIScreenDecoder.decode(edited))
        await pane.react(to: ["enter"], with: noted)
        let recorded = RecordedAnswers()
        let store = Self.store(.omp, pane: pane) { await recorded.append($0) }
        store.update(transcript: Self.transcript(pending: [Self.ompFeaturesAsk]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected an OMP checkbox card, got \(store.content)")
            return
        }
        #expect(card.dialog.focus.notedOrdinals == [2])

        await store.perform(.openNote(ordinal: 2), shownCard: card)
        guard case .card(let opened) = store.content else {
            Issue.record("Expected the card to stay with the note open, got \(store.content)")
            return
        }
        #expect(opened.dialog.focus.notesText == "audit draft")
        #expect(opened.dialog.focus.checked == [2])

        await store.perform(.amend(ordinal: 2, note: "audit only"), shownCard: opened)
        guard case .card(let saved) = store.content else {
            Issue.record("Expected the form to stay blocked after the note, got \(store.content)")
            return
        }
        #expect(saved.dialog.focus.notesText == nil)
        #expect(saved.dialog.focus.checked == [2])
        #expect(store.notice == nil)
        #expect(await pane.keys == [["n"], ["ctrl+u"], ["enter"]])
        #expect(await pane.pastes == ["audit only"])
        // Neither step answers the ask, so nothing marks the Agent working.
        #expect(await recorded.kinds.allSatisfy { $0 == .unknown })
    }

    /// Cards drawn in a window, one at a time, since each takes the key
    /// window. Their accessibility tree needs the Simulator's accessibility
    /// on, as `scripts/run-app-simulator-tests.py` sets it.
    @MainActor
    @Suite(.serialized)
    struct RenderedOMPCards {
        /// `store`'s card in a key window of its own, read through its
        /// accessibility elements.
        @MainActor
        private final class Rendered {
            let window: UIWindow
            let previous: UIWindow?

            init(_ store: BlockedCardStore) throws {
                let scene = try #require(
                    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                previous = scene.keyWindow
                window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(
                    rootView: BlockedCardView(store: store, maxHeight: 430, openTerminal: {}).padding())
                window.makeKeyAndVisible()
            }

            func close() {
                window.isHidden = true
                previous?.makeKeyAndVisible()
            }

            /// Elements by label; a field holding text, by `value: <text>`.
            func elements() async throws -> [String: CGRect] {
                try await Task.sleep(for: .milliseconds(300))
                window.layoutIfNeeded()
                var found: [String: CGRect] = [:]
                func visit(_ element: NSObject) {
                    if element.isAccessibilityElement,
                        let key = element.accessibilityLabel ?? element.accessibilityValue.map({ "value: \($0)" }),
                        found[key] == nil
                    {
                        found[key] = element.accessibilityFrame
                    }
                    for child in element.accessibilityElements ?? [] {
                        if let child = child as? NSObject { visit(child) }
                    }
                    (element as? UIView)?.subviews.forEach(visit)
                }
                visit(window)
                return found
            }
        }

        /// What Stop does sits above Stop, under the field and its button, as it
        /// does under the options of a choice.
        @Test func anOMPTextFieldCardExplainsStopBelowTheField() async throws {
            let pane = FakePane(try ScreenFixture.screen("omp-46-html-form-textarea-a-empty"))
            let store = BlockedCardStore(
                program: .omp,
                io: BlockedScreenIO(readScreen: { try await pane.read() }, sendKeys: { _ in }, paste: { _ in }),
                clock: ManualClock().clock)
            let request = BlockedCardStoreTests.ompAsk(
                "call_ta_2",
                [FakeQuestionTUI.Question(header: "Notes", text: "Release notes", options: [])])
            store.update(transcript: BlockedCardStoreTests.transcript(pending: [request]))
            store.update(activity: .blocked)
            await store.refresh()
            guard case .card = store.content else {
                Issue.record("Expected an OMP textarea card, got \(store.content)")
                return
            }

            let rendered = try Rendered(store)
            defer { rendered.close() }
            let frames = try await rendered.elements()
            // The field's button, under the field.
            let submit = try #require(frames["Submit"])
            let hint = try #require(frames["Stop cancels the question and ends Oh My Pi's turn."])
            let stop = try #require(frames["Stop"])
            #expect(submit.maxY <= hint.minY)
            #expect(hint.maxY <= stop.minY)
        }

        @Test func anOMPChoiceCardOffersANoteOnEachOptionAndEditsASavedOne() async throws {
            let pane = FakePane(try ScreenFixture.screen("omp-49-html-form-note-d-checkbox-noted"))
            let store = BlockedCardStoreTests.store(.omp, pane: pane)
            store.update(transcript: BlockedCardStoreTests.transcript(pending: [BlockedCardStoreTests.ompFeaturesAsk]))
            store.update(activity: .blocked)
            await store.refresh()
            guard case .card = store.content else {
                Issue.record("Expected an OMP checkbox card, got \(store.content)")
                return
            }

            let rendered = try Rendered(store)
            defer { rendered.close() }
            let closed = try await rendered.elements()
            let audit = try #require(closed["Audit logs"])
            let edit = try #require(closed["Edit Note for Audit logs"])
            let add = try #require(closed["Add Note for Auth & SSO"])
            #expect(closed["Add Note for Webhooks"] != nil)
            #expect(closed["Add Note for Audit logs"] == nil)
            // Beside its option, not over it.
            #expect(audit.maxX <= edit.minX)
            #expect(abs(audit.midY - edit.midY) < 2)
            #expect(add.maxY <= edit.minY)

            // The opened note brings its saved text into the card's field.
            await pane.show(try ScreenFixture.screen("omp-49-html-form-note-e-checkbox-edit-open"))
            await store.refresh()
            let open = try await rendered.elements()
            #expect(open["value: audit draft"] != nil)
            #expect(open["Save Note"] != nil)
            #expect(open["Keep"] != nil)
            #expect(open["Edit Note for Audit logs"] == nil)
        }
    }

    @Test func aGuardedQuestionSendsNoKeysAndSaysWhy() async throws {
        let tui = FakeQuestionTUI(.omp, [Self.fruit])
        await tui.holdDraft("my draft text")
        let store = Self.store(tui)
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.focus.composerDraftGuard)

        await store.perform(.choose(ordinal: 1))

        #expect(await tui.keys.isEmpty)
        #expect(store.progress == .ready)
        #expect(
            store.notice
                == "Oh My Pi's input box holds a draft, so keys would go into it. Press Enter in the terminal to "
                + "queue it, or clear it, then answer.")

        // Stop still goes: Esc cancels the question.
        await store.perform(.dismiss)
        #expect(await tui.keys == [["esc"]])
        #expect(await tui.state == .cancelled)
        #expect(await tui.queued.isEmpty)
    }

    // MARK: Grok Build

    /// A digit approves at once. Grok Build records no approval, so the
    /// card keeps it, and the call's row reads Allowed.
    @Test func aGrokApprovalRecordsAllowedOnTheCall() async throws {
        let pane = FakePane(try ScreenFixture.screen("grok-12-permission-command"))
        await pane.react(to: ["3"], with: try ScreenFixture.screen("grok-03-working"))
        let store = Self.store(.grok, pane: pane)
        store.update(transcript: Self.transcript(pending: [Self.grokCommand("call-1", "chmod 644 README.md")]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .grokPermission)
        #expect(card.request?.callID == "call-1")

        await store.perform(.choose(ordinal: 2))

        #expect(await pane.keys == [["3"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.history.calls["call-1"] == .allowed)
    }

    /// The reject row's digit, from its button or from Stop. Grok Build's
    /// transcript records the rejection, so the card keeps nothing.
    @Test func aGrokDenyLeavesTheDeclineToTheTranscript() async throws {
        let request = Self.grokCommand("call-1", "chmod 644 README.md")
        for action in [DialogAction.dismiss, .choose(ordinal: 3)] {
            let pane = FakePane(try ScreenFixture.screen("grok-12-permission-command"))
            await pane.react(to: ["4"], with: try ScreenFixture.screen("grok-01-idle-empty"))
            let store = Self.store(.grok, pane: pane)
            store.update(transcript: Self.transcript(pending: [request]))
            store.update(activity: .blocked)
            await store.refresh()

            await store.perform(action)

            #expect(await pane.keys == [["4"]], "\(action)")
            #expect(store.progress == .ready, "\(action)")
            #expect(store.composerFocusRequest == 0, "\(action)")
            #expect(store.history.isEmpty, "\(action)")
        }
    }

    /// Parallel subagents with one description get identical cards, one
    /// after the other, and herdr stays Blocked between them, so approving
    /// the first shows no effect on screen. Grok Build writes
    /// `subagent_spawned` as the approved subagent starts, which can come
    /// in while the key's effect is checked: the second card's answers stay
    /// on. grok-44 is the second card as Grok drew it after the first's
    /// approval, its subagent running.
    @Test(arguments: [
        ("grok-35-permission-subagent-62", "Sleep 60 then reply done"),
        ("grok-44-permission-second-subagent-120", "Sleep 90 then done"),
    ])
    func aGrokSubagentStartingKeepsTheNextIdenticalCardAnswerable(stem: String, description: String) async throws {
        let first = Self.grokSpawn("call-1", description)
        let second = Self.grokSpawn("call-2", description)
        let pane = FakePane(try ScreenFixture.screen(stem))
        let box = StoreBox()
        let store = BlockedCardStore(
            program: .grok,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { keys in
                    await pane.send(keys)
                    await MainActor.run {
                        box.store?.update(transcript: Self.transcript(pending: [second], running: [first]))
                    }
                },
                paste: { await pane.paste($0) }),
            clock: ManualClock().clock)
        box.store = store
        store.update(transcript: Self.transcript(pending: [first, second]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        let approve = try #require(card.dialog.options.first { $0.role == .approve }?.ordinal)
        #expect(card.dialog.options.contains { $0.role == .decline })

        await store.perform(.choose(ordinal: approve))

        #expect(await pane.keys == [["2"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        // The second card's Approve goes, as its Deny would.
        await store.perform(.choose(ordinal: approve))
        #expect(await pane.keys == [["2"], ["2"]])
    }

    /// Without a start the same answer stays unconfirmed, and a call that
    /// only starts waiting, as Grok writes the second spawn's call once the
    /// first runs, proves nothing. The first call starting later brings the
    /// answers back and drops the hint, also when the transcript shows it
    /// already resolved, as a quick command's would be.
    @Test(arguments: [false, true])
    func aGrokAnswerStaysUnconfirmedUntilACallThatWaitedStarts(alreadyResolved: Bool) async throws {
        let first = Self.grokSpawn("call-1", "Sleep 60 then reply done")
        let second = Self.grokSpawn("call-2", "Sleep 60 then reply done")
        let pane = FakePane(try ScreenFixture.screen("grok-35-permission-subagent-62"))
        let store = Self.store(.grok, pane: pane)
        store.update(transcript: Self.transcript(pending: [first]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        let approve = try #require(card.dialog.options.first { $0.role == .approve }?.ordinal)

        await store.perform(.choose(ordinal: approve))

        #expect(await pane.keys == [["2"]])
        #expect(store.progress == .unconfirmed)
        #expect(store.notice == "The Agent hasn't responded yet. Answer in the terminal if it stays.")
        store.update(transcript: Self.transcript(pending: [first, second]))
        await store.refresh()
        #expect(store.progress == .unconfirmed)
        await store.perform(.choose(ordinal: approve))
        #expect(await pane.keys == [["2"]])

        store.update(
            transcript: alreadyResolved
                ? Self.transcript(pending: [second], resolved: [first])
                : Self.transcript(pending: [second], running: [first]))

        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        await store.perform(.choose(ordinal: approve))
        #expect(await pane.keys == [["2"], ["2"]])
    }

    /// Only a call the card could be answering shows its answer took. The
    /// previous card's call can start late, or read as already done, after
    /// the next card's keys went out, which shows nothing about them; the
    /// next card's own call starting does. grok-44 follows grok-35 here as
    /// the card for another subagent.
    @Test(arguments: [false, true])
    func aGrokAnswerIgnoresThePreviousCardsCallStartingLate(alreadyResolved: Bool) async throws {
        let first = Self.grokSpawn("call-1", "Sleep 60 then reply done")
        let second = Self.grokSpawn("call-2", "Sleep 90 then done")
        let pane = FakePane(try ScreenFixture.screen("grok-35-permission-subagent-62"))
        await pane.react(to: ["2"], with: try ScreenFixture.screen("grok-44-permission-second-subagent-120"))
        let store = Self.store(.grok, pane: pane)
        store.update(transcript: Self.transcript(pending: [first, second]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        let approve = try #require(card.dialog.options.first { $0.role == .approve }?.ordinal)
        await store.perform(.choose(ordinal: approve))
        #expect(store.progress == .ready)
        guard case .card(let next) = store.content else {
            Issue.record("Expected the next card, got \(store.content)")
            return
        }
        #expect(next.dialog.title == "Allow Sleep 90 then done")

        await store.perform(.choose(ordinal: approve))
        #expect(await pane.keys == [["2"], ["2"]])
        #expect(store.progress == .unconfirmed)
        store.update(
            transcript: alreadyResolved
                ? Self.transcript(pending: [second], resolved: [first])
                : Self.transcript(pending: [second], running: [first]))

        #expect(store.progress == .unconfirmed)
        #expect(store.notice == "The Agent hasn't responded yet. Answer in the terminal if it stays.")
        await store.perform(.choose(ordinal: approve))
        #expect(await pane.keys == [["2"], ["2"]])
        store.update(transcript: Self.transcript(running: [first, second]))
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
    }

    /// A card that matches no waiting call, as when the transcript records
    /// its command otherwise, still has its answer brought back by any
    /// call that waited starting, as before calls were matched to cards.
    @Test func aGrokCardMatchingNoCallWaitsOnAnyCallThatWaited() async throws {
        let other = Self.grokCommand("call-1", "ls -la")
        let pane = FakePane(try ScreenFixture.screen("grok-12-permission-command"))
        let store = Self.store(.grok, pane: pane)
        store.update(transcript: Self.transcript(pending: [other]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.subject.command == "chmod 644 README.md")
        let approve = try #require(card.dialog.options.first { $0.role == .approve }?.ordinal)
        await store.perform(.choose(ordinal: approve))
        #expect(store.progress == .unconfirmed)

        store.update(transcript: Self.transcript(running: [other]))

        #expect(store.progress == .ready)
        #expect(store.notice == nil)
    }

    /// While herdr reports Blocked, a call Grok Build hasn't started reads
    /// as waiting, also one that needs no approval, so a command starting
    /// beside a subagent's card shows nothing about its answer. The spawn
    /// starting does.
    @Test func aGrokCommandStartingLeavesASubagentAnswerUnconfirmed() async throws {
        let spawn = Self.grokSpawn("call-1", "Sleep 60 then reply done")
        let command = Self.grokCommand("call-2", "git status")
        let pane = FakePane(try ScreenFixture.screen("grok-35-permission-subagent-62"))
        let store = Self.store(.grok, pane: pane)
        store.update(transcript: Self.transcript(pending: [spawn, command]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        let approve = try #require(card.dialog.options.first { $0.role == .approve }?.ordinal)
        await store.perform(.choose(ordinal: approve))
        #expect(store.progress == .unconfirmed)

        store.update(transcript: Self.transcript(pending: [spawn], running: [command]))

        #expect(store.progress == .unconfirmed)
        store.update(transcript: Self.transcript(running: [command, spawn]))
        #expect(store.progress == .ready)
    }

    /// Where Grok Build cut the card's question at its edge with `…`, the
    /// title still names its subagent by the description's start, with
    /// each run of whitespace read as one space, so another subagent's
    /// call starting leaves the answer unconfirmed.
    @Test(arguments: ["Sleep 60 then reply done", "Sleep 60  then\nreply done"])
    func aCutGrokSubagentCardWaitsOnItsOwnCall(description: String) async throws {
        let spawn = Self.grokSpawn("call-1", description)
        let other = Self.grokSpawn("call-2", "Sleep 90 then done")
        let pane = FakePane(try GrokCards.screen("synthetic-subagent-permission-40"))
        let store = Self.store(.grok, pane: pane)
        store.update(transcript: Self.transcript(pending: [other, spawn]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.title == "Allow Sleep 60 then reply d…")
        let approve = try #require(card.dialog.options.first { $0.role == .approve }?.ordinal)
        await store.perform(.choose(ordinal: approve))
        #expect(store.progress == .unconfirmed)

        store.update(transcript: Self.transcript(pending: [spawn], running: [other]))

        #expect(store.progress == .unconfirmed)
        store.update(transcript: Self.transcript(running: [other, spawn]))
        #expect(store.progress == .ready)
    }

    /// Only Grok Build writes a call's start once its card is answered.
    /// Claude Code's open calls read waiting or running from herdr's status
    /// alone, so one that reads running brings nothing back.
    @Test func outsideGrokBuildACallThatReadsRunningLeavesTheAnswerUnconfirmed() async throws {
        let pane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        let store = Self.store(.claude, pane: pane)
        let waiting = Self.bash("toolu_x", "echo other")
        store.update(transcript: Self.transcript(pending: [waiting]))
        store.update(activity: .blocked)
        await store.refresh()
        await store.perform(.choose(ordinal: 1))
        #expect(store.progress == .unconfirmed)

        store.update(transcript: Self.transcript(running: [waiting]))

        #expect(store.progress == .unconfirmed)
    }

    // MARK: OpenCode

    /// The permission to read `.env` matches the session's read of it, not
    /// the command before it, so Reject goes as Esc. OpenCode records the
    /// rejection, so the card keeps nothing.
    @Test func anOpenCodePermissionMatchesItsPendingCall() async throws {
        let read = Self.openCodeRead("call_r", "/Users/developer/work/heeler-tmp-chat/opencode-a/project/.env")
        for action in [DialogAction.choose(ordinal: 3), .dismiss] {
            let pane = FakePane(try ScreenFixture.screen("opencode-10-permission-180"))
            await pane.react(to: ["esc"], with: try ScreenFixture.screen("opencode-08-working-180"))
            let store = Self.store(.opencode, pane: pane)
            store.update(transcript: Self.transcript(pending: [Self.bash("call_s", "ls -la"), read]))
            store.update(activity: .blocked)
            await store.refresh()
            guard case .card(let card) = store.content else {
                Issue.record("Expected a card, got \(store.content)")
                return
            }
            #expect(card.dialog.kind == .openCodePermission)
            #expect(card.request?.callID == "call_r")

            await store.perform(action)

            #expect(await pane.keys == [["esc"]], "\(action)")
            #expect(store.progress == .ready, "\(action)")
            #expect(store.notice == nil, "\(action)")
            #expect(store.composerFocusRequest == 0, "\(action)")
            #expect(store.history.isEmpty, "\(action)")
        }
    }

    /// Esc dismisses a matched question, and OpenCode records the dismissal
    /// ("The user dismissed this question"), so the card keeps nothing and
    /// the row shows the transcript's Declined.
    @Test func anOpenCodeQuestionDismissKeepsNoCardAnswer() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-13-question-180"))
        await pane.react(to: ["esc"], with: try ScreenFixture.screen("opencode-21-done-interrupted-180"))
        let store = Self.store(.opencode, pane: pane)
        let asked = ChatPendingRequest(
            entryID: ChatEntryID("call_q"), callID: "call_q", kind: .question, toolName: "question",
            summary: "Do you prefer red or blue?")
        store.update(transcript: Self.transcript(pending: [asked]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .openCodeQuestion)
        #expect(card.request?.callID == "call_q")

        await store.perform(.dismiss)

        #expect(await pane.keys == [["esc"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.history.isEmpty)
    }

    /// Right moves the fill to Always allow, checked there before Enter. A
    /// Right that leaves the fill where it was stops before Enter.
    @Test func alwaysAllowPassesItsFocusCheck() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-10-permission-180"))
        await pane.react(to: ["right"], with: try ScreenFixture.screen("opencode-11-permission-right1-180"))
        await pane.react(to: ["enter"], with: try ScreenFixture.screen("opencode-08-working-180"))
        let store = Self.store(.opencode, pane: pane)
        let read = Self.openCodeRead("call_r", "/Users/developer/work/heeler-tmp-chat/opencode-a/project/.env")
        store.update(transcript: Self.transcript(pending: [read]))
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 2))

        #expect(await pane.keys == [["right"], ["enter"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.history.calls["call_r"] == .allowed)

        let stuck = FakePane(try ScreenFixture.screen("opencode-10-permission-180"))
        let stuckStore = Self.store(.opencode, pane: stuck)
        stuckStore.update(activity: .blocked)
        await stuckStore.refresh()

        await stuckStore.perform(.choose(ordinal: 2))

        #expect(await stuck.keys == [["right"]])
        #expect(
            stuckStore.notice
                == "The dialog didn't respond the way Kevin expected, so it stopped. Finish here or in the terminal.")
    }

    /// From Reject, Allow once is two Lefts away, each checked, then Enter.
    @Test func allowOnceFromRejectMovesTwiceAndConfirms() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-12-permission-right2-180"))
        await pane.react(
            to: ["left"],
            withEach: [
                try ScreenFixture.screen("opencode-11-permission-right1-180"),
                try ScreenFixture.screen("opencode-10-permission-180"),
            ])
        await pane.react(to: ["enter"], with: try ScreenFixture.screen("opencode-08-working-180"))
        let store = Self.store(.opencode, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["left"], ["left"], ["enter"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
    }

    /// OpenCode draws every shell command's permission alike but for its
    /// `$` line, so a tap on the card for `git status` sends nothing once
    /// the screen asks about `rm -rf build`.
    @Test func aShellCommandThatChangedBeforeTheTapGetsNoKeys() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-27-permission-shell-180"))
        let store = Self.store(.opencode, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        await pane.show(try ScreenFixture.screen("opencode-29-permission-shell-next-180"))

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys.isEmpty)
        #expect(store.notice == "This prompt changed. Check it before answering.")
        guard case .card(let card) = store.content else {
            Issue.record("Expected the next command's card, got \(store.content)")
            return
        }
        #expect(card.dialog.subject.command == "rm -rf build")
    }

    /// With Always allow focused in the terminal, OpenCode shows the rule
    /// in place of the command. A card that showed the command answers
    /// only once it shows the rule too.
    @Test func aCardAnswersOnlyTheLinesItShows() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-27-permission-shell-180"))
        await pane.react(to: ["enter"], with: try ScreenFixture.screen("opencode-08-working-180"))
        let store = Self.store(.opencode, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        await pane.show(try ScreenFixture.screen("opencode-28-permission-shell-right1-180"))

        await store.perform(.choose(ordinal: 2))

        #expect(await pane.keys.isEmpty)
        #expect(store.notice == "This prompt changed. Check it before answering.")
        guard case .card(let card) = store.content else {
            Issue.record("Expected the rule's card, got \(store.content)")
            return
        }
        #expect(card.dialog.subject.notes.last == "- git status *")

        await store.perform(.choose(ordinal: 2))
        #expect(await pane.keys == [["enter"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
    }

    /// After an answer OpenCode can show the next command's permission
    /// while herdr stays Blocked. Its `$` line confirms the answer, and a
    /// tap on it waits out the grace from when it showed.
    @Test func theNextShellCommandConfirmsTheAnswer() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-27-permission-shell-180"))
        await pane.react(to: ["enter"], with: try ScreenFixture.screen("opencode-29-permission-shell-next-180"))
        let clock = ManualClock()
        let store = Self.store(.opencode, pane: pane, clock: clock)
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["enter"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        guard case .card(let card) = store.content else {
            Issue.record("Expected the next command's card, got \(store.content)")
            return
        }
        #expect(card.dialog.subject.command == "rm -rf build")

        let sleeps = clock.sleeps.count
        await pane.react(to: ["enter"], with: try ScreenFixture.screen("opencode-08-working-180"))
        await store.perform(.choose(ordinal: 1))
        #expect(await pane.keys == [["enter"], ["enter"]])
        #expect(clock.sleeps.dropFirst(sleeps).first == .milliseconds(150))
    }

    /// An answer that showed no effect keeps the answers off while its
    /// permission stays, and the next command's brings them back. After
    /// Always allow the answer's last read showed the rule, so the next
    /// command's rule tells it apart as well.
    @Test func theNextShellCommandReleasesAnUnconfirmedAnswer() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-27-permission-shell-180"))
        let store = Self.store(.opencode, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        await store.perform(.choose(ordinal: 1))
        #expect(await pane.keys == [["enter"]])
        #expect(store.progress == .unconfirmed)
        await store.refresh()
        #expect(store.progress == .unconfirmed)

        await pane.show(try ScreenFixture.screen("opencode-29-permission-shell-next-180"))
        await store.refresh()
        #expect(store.progress == .ready)
        #expect(store.notice == nil)

        let always = FakePane(try ScreenFixture.screen("opencode-27-permission-shell-180"))
        await always.react(to: ["right"], with: try ScreenFixture.screen("opencode-28-permission-shell-right1-180"))
        let alwaysStore = Self.store(.opencode, pane: always)
        alwaysStore.update(activity: .blocked)
        await alwaysStore.refresh()
        await alwaysStore.perform(.choose(ordinal: 2))
        #expect(await always.keys == [["right"], ["enter"]])
        #expect(alwaysStore.progress == .unconfirmed)
        await alwaysStore.refresh()
        #expect(alwaysStore.progress == .unconfirmed)

        // `rm -rf build`'s permission with Always allow focused.
        let rule = try ScreenFixture.text("opencode-28-permission-shell-right1-180")
        try #require(rule.components(separatedBy: "- git status *").count == 2)
        await always.show(ANSIScreenDecoder.decode(rule.replacingOccurrences(of: "- git status *", with: "- rm *        ")))
        await alwaysStore.refresh()
        #expect(alwaysStore.progress == .ready)
    }

    /// The next command's permission is a new dialog: the card unfolds,
    /// and a tap waits out the grace from when it showed.
    @Test func theNextShellCommandUnfoldsTheCardAndRestartsTheGrace() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-27-permission-shell-180"))
        await pane.react(to: ["enter"], with: try ScreenFixture.screen("opencode-08-working-180"))
        let clock = ManualClock()
        let store = Self.store(.opencode, pane: pane, clock: clock)
        store.update(activity: .blocked)
        await store.refresh()
        store.isCollapsed = true
        clock.advance(.seconds(5))

        await pane.show(try ScreenFixture.screen("opencode-29-permission-shell-next-180"))
        await store.refresh()
        #expect(!store.isCollapsed)

        await store.perform(.choose(ordinal: 1))
        #expect(await pane.keys == [["enter"]])
        #expect(clock.sleeps == [.milliseconds(150)])
        #expect(store.progress == .ready)
    }

    /// Always allow's focus swaps the command's line for the rule's on the
    /// same card; the next command's permission makes a new one.
    @Test func onlyTheNextShellCommandMakesANewCard() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-27-permission-shell-180"))
        let store = Self.store(.opencode, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        let card = store.dialogGeneration

        await pane.show(try ScreenFixture.screen("opencode-28-permission-shell-right1-180"))
        await store.refresh()
        #expect(store.dialogGeneration == card)
        await pane.show(try ScreenFixture.screen("opencode-27-permission-shell-180"))
        await store.refresh()
        #expect(store.dialogGeneration == card)

        await pane.show(try ScreenFixture.screen("opencode-29-permission-shell-next-180"))
        await store.refresh()
        #expect(store.dialogGeneration != card)
    }

    /// OpenCode's prompt would act on the key pad's keys, so a block with
    /// no dialog on screen gets a note in their place, once the quiet time
    /// has passed.
    @Test func anOpenCodeBlockWithoutADialogOffersNoKeys() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-02-session-empty-180"))
        let clock = ManualClock()
        let store = Self.store(.opencode, pane: pane, clock: clock)
        store.update(activity: .blocked)

        await store.refresh()
        #expect(store.content == .none)
        #expect(store.unreadableNote == nil)
        clock.advance(.seconds(2))
        await store.refresh()

        #expect(!ChatProgram.opencode.offersKeysWhenBlockedWithoutDialog)
        #expect(store.content == .unreadable)
        #expect(store.unreadableNote == Self.openCodeBlockedNote)
        #expect(await pane.keys.isEmpty)

        // A screen read that fails says the same.
        let unread = BlockedCardStore(program: .opencode, io: .unavailable, clock: clock.clock)
        unread.update(activity: .blocked)
        clock.advance(.seconds(2))
        await unread.refresh()
        #expect(unread.content == .unreadable)
        #expect(unread.unreadableNote == Self.openCodeBlockedNote)

        store.update(activity: .working)
        #expect(store.content == .none)
        #expect(store.unreadableNote == nil)
    }

    /// The panel draws in place of the prompt, and of a request waiting
    /// there, at any width. It comes first, even after a failed turn.
    @Test func aPanelOverTheRequestSaysToCloseIt() async throws {
        for stem in ["opencode-15-subagent-panel-180", "opencode-41-subagent-panel-62"] {
            let pane = FakePane(try ScreenFixture.screen(stem))
            let clock = ManualClock()
            let store = Self.store(.opencode, pane: pane, clock: clock)
            store.update(transcript: Self.failedTurn("Provider error: connection refused"))
            store.update(activity: .blocked)
            clock.advance(.seconds(2))

            await store.refresh()

            #expect(store.content == .unreadable, "\(stem)")
            #expect(
                store.unreadableNote
                    == "OpenCode's subagent panel covers its request. Close the panel in the terminal to answer it.",
                "\(stem)")
            #expect(await pane.keys.isEmpty, "\(stem)")
        }
    }

    /// herdr reports OpenCode Blocked when a model request fails. The note
    /// quotes the failure: the newest turn's ending, or an error it shows
    /// before the turn ends. A failure in an earlier turn says nothing.
    @Test func aFailedTurnExplainsTheBlock() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-02-session-empty-180"))
        let clock = ManualClock()
        let store = Self.store(.opencode, pane: pane, clock: clock)
        store.update(transcript: Self.failedTurn("Provider error: connection refused"))
        store.update(activity: .blocked)
        clock.advance(.seconds(2))

        await store.refresh()

        #expect(store.content == .unreadable)
        #expect(
            store.unreadableNote
                == "OpenCode stopped with an error: Provider error: connection refused. Chat sends no messages "
                + "while OpenCode reports Blocked, so continue in the terminal.")

        // A step's error, before the row that ends the turn.
        var open = Self.failedTurn("Rate limit reached.\n  Retry later.")
        open.turns[0].ending = nil
        store.update(transcript: open)
        await store.refresh()
        #expect(
            store.unreadableNote
                == "OpenCode stopped with an error: Rate limit reached. Retry later. Chat sends no messages "
                + "while OpenCode reports Blocked, so continue in the terminal.")

        // A question or an exclamation ends the sentence by itself, as
        // OpenCode 2.0.32 words a refused connection, and so does a
        // full-width period, as a Japanese error or fallback ends.
        for failure in [
            "ConnectionRefused: Unable to connect. Is the computer able to access the url?",
            "Quota exhausted!",
            "ターンが失敗しました。",
        ] {
            store.update(transcript: Self.failedTurn(failure))
            await store.refresh()
            #expect(
                store.unreadableNote
                    == "OpenCode stopped with an error: \(failure) Chat sends no messages while OpenCode reports "
                    + "Blocked, so continue in the terminal.")
        }

        // A long error is cut, and its ellipsis ends the sentence.
        store.update(transcript: Self.failedTurn(String(repeating: "x", count: 300)))
        await store.refresh()
        #expect(
            store.unreadableNote
                == "OpenCode stopped with an error: \(String(repeating: "x", count: 200))… Chat sends no "
                + "messages while OpenCode reports Blocked, so continue in the terminal.")

        // The next turn opened, and has shown no error.
        var next = Self.failedTurn("Provider error: connection refused")
        let prompt = ChatEntryID("oc:msg_next")
        next.entries.append(
            ChatEntry(id: prompt, sourceOffset: 3, content: .user(ChatUserMessage(text: "Reply with the word kiwi"))))
        next.turns.append(ChatTurn(firstEntryID: prompt))
        store.update(transcript: next)
        await store.refresh()
        #expect(store.unreadableNote == Self.openCodeBlockedNote)
    }

    /// The reject-feedback stage is a dialog Heeler doesn't answer: its
    /// excerpt shows what the keys would answer, so the pad stays.
    @Test func anUnrecognizedOpenCodeDialogKeepsTheKeyPad() async throws {
        let pane = FakePane(try ScreenFixture.screen("opencode-25-reject-feedback-180"))
        let clock = ManualClock()
        let store = Self.store(.opencode, pane: pane, clock: clock)
        store.update(transcript: Self.failedTurn("Provider error: connection refused"))
        store.update(activity: .blocked)
        clock.advance(.seconds(2))

        await store.refresh()

        guard case .generic = store.content else {
            Issue.record("Expected the generic card, got \(store.content)")
            return
        }
        #expect(store.unreadableNote == nil)
        await store.sendKeys(["esc"])
        #expect(await pane.keys == [["esc"]])
    }

    // MARK: Antigravity CLI

    /// herdr 0.9.5 reports agy idle under its file dialogs, a command's
    /// note field and a question's answer field; an open call that asks
    /// the user stands in for Blocked there.
    @Test(arguments: [
        ("agy-47-perm-file-edit-default-120x40", BlockedDialogKind.agyFileEdit, "agy:5:tool:0"),
        ("agy-99-perm-file-create-default-62x41", .agyFileCreate, "agy:6:tool:0"),
        ("agy-109-perm-run-command-amend-62x41", .agyCommand, "agy:7:tool:0"),
        ("agy-104-ask-question-writein-after-digit-62x41", .agyQuestion, "agy:8:tool:0"),
    ])
    func anIdleAgyWithAnOpenCallThatAsksShowsItsDialog(stem: String, kind: BlockedDialogKind, callID: String)
        async throws
    {
        let pane = FakePane(try ScreenFixture.screen(stem))
        let store = Self.store(.agy, pane: pane)
        let requests = [
            Self.agyCall("agy:5:tool:0", "replace_file_content", .fileEdit, "/Users/developer/projects/fruits/fruits.txt"),
            Self.agyCall("agy:6:tool:0", "write_to_file", .fileWrite, "/Users/developer/projects/fruits2/a3note.txt"),
            Self.agyCall("agy:7:tool:0", "run_command", .command, "echo a3-hi"),
            Self.agyCall("agy:8:tool:0", "ask_question", .question, "Which pet do you prefer?"),
        ]
        // An idle agy's command row reads `no result`, its call still open.
        store.update(transcript: Self.agyTranscript(open: requests, status: .noResult))
        store.update(activity: .idle)

        await store.refresh()

        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == kind)
        #expect(card.request?.callID == callID)
    }

    /// agy under `NO_COLOR` draws the same dialogs without colors, and with
    /// agy read as idle the open call stands in for Blocked there as it
    /// does in agy's colors. The file dialogs cut the path at 92 columns,
    /// so the call's whole path matches by its start.
    @Test(arguments: [
        ("agy-139-nocolor-perm-file-create-92x47", BlockedDialogKind.agyFileCreate),
        ("agy-141-nocolor-perm-file-edit-92x47", .agyFileEdit),
        ("agy-135-nocolor-perm-run-command-92x47", .agyCommand),
        ("agy-144-nocolor-ask-question-multi-q1-92x47", .agyQuestion),
        ("agy-148-nocolor-ask-question-multiselect-92x47", .agyQuestion),
    ])
    func anIdleColorlessAgyWithAnOpenCallThatAsksShowsItsDialog(stem: String, kind: BlockedDialogKind) async throws {
        let pane = FakePane(try ScreenFixture.screen(stem))
        let store = Self.store(.agy, pane: pane)
        let call = try #require(Self.colorlessCalls[stem])
        store.update(transcript: Self.agyTranscript(open: [call], status: .noResult))
        store.update(activity: .idle)

        await store.refresh()

        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == kind)
        #expect(card.request?.callID == call.callID)
    }

    /// The open call each colorless dialog asks for.
    private static let colorlessCalls: [String: ChatPendingRequest] = {
        let file =
            "/Users/developer/projects/heeler-acceptance/mac-core-2026-11-08/no-color-captures-agy-153-"
            + "herdr095workspaceprobefolder/agy-research/probe-b/proj2/nc.txt"
        return [
            "agy-139-nocolor-perm-file-create-92x47": agyCall("agy:10:tool:0", "write_to_file", .fileWrite, file),
            "agy-141-nocolor-perm-file-edit-92x47": agyCall("agy:11:tool:0", "replace_file_content", .fileEdit, file),
            "agy-135-nocolor-perm-run-command-92x47": agyCall(
                "agy:12:tool:0", "run_command", .command, "echo nc-check"),
            "agy-144-nocolor-ask-question-multi-q1-92x47": agyCall(
                "agy:13:tool:0", "ask_question", .question, "Which color?"),
            "agy-148-nocolor-ask-question-multiselect-92x47": agyCall(
                "agy:14:tool:0", "ask_question", .question, "Which fruits do you like?"),
        ]
    }()

    /// The trust prompt under `NO_COLOR` shows before agy reports a session,
    /// which an idle agy is read for alone.
    @Test func anIdleColorlessAgyAwaitingItsSessionShowsTheTrustPrompt() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-152-nocolor-trust-prompt-92x47"))
        let store = Self.store(.agy, pane: pane)
        store.update(activity: .idle)
        store.update(awaitingSession: true)

        await store.refresh()

        guard case .card(let card) = store.content else {
            Issue.record("Expected the trust card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .agyWorkspaceTrust)
    }

    /// Without an open call that asks, an idle agy isn't read: a read or a
    /// command sent to the background has no dialog.
    @Test func anIdleAgyWithoutAnOpenCallThatAsksIsNotRead() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-47-perm-file-edit-default-120x40"))
        let store = Self.store(.agy, pane: pane)
        store.update(
            transcript: Self.agyTranscript(
                open: [Self.agyCall("agy:3:tool:0", "view_file", .fileRead, "/Users/developer/projects/fruits/a.txt")],
                status: .noResult))
        store.update(activity: .idle)
        await store.refresh()
        #expect(store.content == .none)
        #expect(await pane.reads == 0)

        // A command in the background has its result, so the reducer offers
        // no request for it.
        let background = Self.agyCall("agy:4:tool:0", "run_command", .command, "sleep 40")
        var transcript = Self.agyTranscript(open: [background], status: .started)
        transcript.pendingRequests = []
        store.update(transcript: transcript)
        await store.refresh()
        #expect(store.content == .none)
        #expect(await pane.reads == 0)

        // Another program's idle open call reads nothing either.
        let grok = Self.store(.grok, pane: pane)
        grok.update(transcript: Self.agyTranscript(open: [background], status: .noResult))
        grok.update(activity: .idle)
        await grok.refresh()
        #expect(await pane.reads == 0)
    }

    /// agy started again where an earlier agy exited: the box above
    /// `Resume with -c` is that agy's, so the dialog under it shows as its
    /// card, not the key pad, after the moment Blocked waits for one.
    @Test func aBlockedAgyUnderAnExitedAgyShowsItsDialog() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-200-perm-run-command-under-exited-agy-62x46"))
        let clock = ManualClock()
        let store = Self.store(.agy, pane: pane, clock: clock)
        let command = Self.agyCall("agy:9:tool:0", "run_command", .command, "sleep 54")
        store.update(transcript: Self.agyTranscript(open: [command], status: .awaitingApproval))
        store.update(activity: .blocked)
        clock.advance(.seconds(2))

        await store.refresh()

        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .agyCommand)
        #expect(card.request?.callID == command.callID)
    }

    /// The card's answer waits on the call: a re-read in which the idle
    /// command's row reads `no result` releases nothing, its result does.
    @Test func anAgyAnswerThatShowedNoEffectWaitsForItsCallsResult() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-108-perm-run-command-62x41"))
        let clock = ManualClock()
        let store = Self.store(.agy, pane: pane, clock: clock)
        let command = Self.agyCall("agy:7:tool:0", "run_command", .command, "echo a3-hi")
        store.update(transcript: Self.agyTranscript(open: [command], status: .awaitingApproval))
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        #expect(store.progress == .unconfirmed)
        store.update(activity: .idle)
        store.update(transcript: Self.agyTranscript(open: [command], status: .noResult))
        #expect(store.progress == .unconfirmed)

        var resolved = Self.agyTranscript(open: [command], status: .succeeded)
        resolved.pendingRequests = []
        store.update(transcript: resolved)
        #expect(store.progress == .ready)
        #expect(store.content == .none)
    }

    /// Esc on a permission stops the turn and agy records nothing, so the
    /// card keeps the stop; Esc on a question skips it, which agy records.
    @Test func anAgyStopIsKeptAndASkipIsNot() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-108-perm-run-command-62x41"))
        await pane.react(to: ["esc"], with: try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        let store = Self.store(.agy, pane: pane)
        let command = Self.agyCall("agy:7:tool:0", "run_command", .command, "echo a3-hi")
        store.update(transcript: Self.agyTranscript(open: [command], status: .awaitingApproval))
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.dismiss)

        #expect(await pane.keys == [["esc"]])
        #expect(store.progress == .ready)
        #expect(store.composerFocusRequest == 1)
        #expect(store.history.calls == ["agy:7:tool:0": .stopped])

        await pane.show(try ScreenFixture.screen("agy-41-ask-question-single-120x40"))
        let question = Self.agyCall("agy:9:tool:0", "ask_question", .question, "Which fruit do you prefer?")
        let asker = Self.store(.agy, pane: pane)
        asker.update(transcript: Self.agyTranscript(open: [question], status: .awaitingApproval))
        asker.update(activity: .blocked)
        await asker.refresh()

        await asker.perform(.dismiss)

        #expect(await pane.keys.suffix(1) == [["esc"]])
        #expect(asker.progress == .ready)
        #expect(asker.composerFocusRequest == 0)
        #expect(asker.history.isEmpty)
    }

    /// Two questions filled in on the card: the first page's digit turns
    /// to the second, whose digit answers both.
    @Test func anAgyTwoQuestionFormAnswersEachPage() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-44-ask-question-multi-120x40"))
        await pane.react(to: ["2"], with: try ScreenFixture.screen("agy-45-ask-question-multi-q2-120x40"))
        await pane.react(to: ["1"], with: try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        let store = Self.store(.agy, pane: pane)
        var ask = Self.agyCall("agy:9:tool:0", "ask_question", .question, "What is your favorite color?")
        ask.questions = [
            ChatQuestion(text: "What is your favorite color?", options: ["Red", "Blue"].map { .init(label: $0) }),
            ChatQuestion(text: "What is your favorite season?", options: ["Summer", "Winter"].map { .init(label: $0) }),
        ]
        store.update(transcript: Self.agyTranscript(open: [ask], status: .awaitingApproval))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content, QuestionForm(card: card) != nil else {
            Issue.record("Expected a form, got \(store.content)")
            return
        }

        await store.submit([.option(1), .option(0)])

        #expect(await pane.keys == [["2"], ["1"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.content == .none)
    }

    /// A multi-select answer with a written one. The screens stand in for
    /// the check's digit and the paste: agy drew them after Space checked
    /// apple, `Write-in...`'s digit, `mango` typed, and Enter, which
    /// submitted `A1: apple, mango`.
    @Test func anAgySelectionGoesWithItsWrittenAnswer() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-154-ask-question-multiselect-120x40"))
        await pane.react(to: ["1"], with: try ScreenFixture.screen("agy-155-ask-question-multiselect-checked-120x40"))
        await pane.react(
            to: ["4"], with: try ScreenFixture.screen("agy-156-ask-question-multiselect-writein-open-checked-120x40"))
        await pane.react(
            toPaste: "mango",
            with: try ScreenFixture.screen("agy-157-ask-question-multiselect-writein-typed-checked-120x40"))
        await pane.react(
            to: ["enter"], with: try ScreenFixture.screen("agy-159-working-after-multiselect-writein-120x40"))
        let store = Self.store(.agy, pane: pane)
        let ask = Self.agyCall("agy:1:tool:0", "ask_question", .question, "Which fruits do you like?")
        store.update(transcript: Self.agyTranscript(open: [ask], status: .awaitingApproval))
        store.update(activity: .blocked)
        await store.refresh()

        await store.perform(.submitSelection([1], text: "mango"))

        #expect(await pane.keys == [["1"], ["4"], ["enter"]])
        #expect(await pane.pastes == ["mango"])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.content == .none)
    }

    /// The probe's two questions filled in on the card, apple already
    /// checked in the terminal: the first page's written answer goes out
    /// with that check in one Enter, which turns the page, and the second
    /// page's Skip in its turn (`A1: apple, mango`, `A2: User Skipped`).
    @Test func anAgyFormSendsAPagesWrittenAnswerWithItsChecks() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-163-ask-question-multiselect-q1-of-2-checked-120x40"))
        await pane.react(
            to: ["4"], with: try ScreenFixture.screen("agy-164-ask-question-multiselect-q1-of-2-writein-open-120x40"))
        await pane.react(
            toPaste: "mango",
            with: try ScreenFixture.screen("agy-166-ask-question-multiselect-q1-of-2-writein-typed-120x40"))
        await pane.react(
            to: ["enter"], with: try ScreenFixture.screen("agy-167-ask-question-q2-after-multiselect-writein-120x40"))
        await pane.react(
            to: ["esc"], with: try ScreenFixture.screen("agy-168-idle-after-writein-and-skipped-question-120x40"))
        let store = Self.store(.agy, pane: pane)
        var ask = Self.agyCall("agy:9:tool:0", "ask_question", .question, "Which fruits do you like?")
        ask.questions = [
            ChatQuestion(
                text: "Which fruits do you like?", options: ["apple", "banana", "cherry"], isMultiSelect: true),
            ChatQuestion(text: "Which size?", options: ["small", "large"]),
        ]
        store.update(transcript: Self.agyTranscript(open: [ask], status: .awaitingApproval))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content, QuestionForm(card: card) != nil else {
            Issue.record("Expected a form, got \(store.content)")
            return
        }

        await store.submit([.options([0], text: "mango"), .skipped])

        #expect(await pane.keys == [["4"], ["enter"], ["esc"]])
        #expect(await pane.pastes == ["mango"])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.content == .none)
    }

    /// agy writes a call's result only once it has run, and can draw the
    /// next dialog first: a second edit of the same file. The answered call
    /// stays out of that card's match until the transcript resolves it.
    @Test func anAnsweredAgyCallNeverStandsInForTheNextDialog() async throws {
        let first = try ScreenFixture.text("agy-47-perm-file-edit-default-120x40")
        let padded = "date" + String(repeating: " ", count: 108)
        try #require(first.contains(padded))
        let second = first.replacingOccurrences(of: padded, with: "fig" + String(repeating: " ", count: 109))
        let pane = FakePane(ANSIScreenDecoder.decode(first))
        await pane.react(to: ["1"], with: ANSIScreenDecoder.decode(second))
        let store = Self.store(.agy, pane: pane)
        let path = "/Users/developer/projects/fruits/fruits.txt"
        let date = Self.agyCall("agy:24:tool:0", "edit_file", .fileEdit, path)
        let fig = Self.agyCall("agy:24:tool:1", "edit_file", .fileEdit, path)
        store.update(transcript: Self.agyTranscript(open: [date, fig], status: .awaitingApproval))
        store.update(activity: .idle)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.request?.callID == "agy:24:tool:0")

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        guard case .card(let next) = store.content else {
            Issue.record("Expected the next card, got \(store.content)")
            return
        }
        #expect(next.dialog.body.last == "2  +  fig")
        #expect(next.request?.callID == "agy:24:tool:1")
        await store.refresh()
        guard case .card(let refreshed) = store.content else { return }
        #expect(refreshed.request?.callID == "agy:24:tool:1")

        // Once the transcript resolves it, the call no longer waits at all.
        store.update(transcript: Self.agyTranscript(open: [fig], status: .awaitingApproval))
        await store.refresh()
        guard case .card(let resolved) = store.content else { return }
        #expect(resolved.request?.callID == "agy:24:tool:1")
    }

    /// Antigravity CLI numbers calls by step, so the next conversation's
    /// call can have an answered one's id.
    @Test func anotherConversationsAgyCallIsNotTheAnsweredOne() async throws {
        let edit = try ScreenFixture.screen("agy-47-perm-file-edit-default-120x40")
        let pane = FakePane(edit)
        await pane.react(to: ["1"], with: try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        let store = Self.store(.agy, pane: pane)
        let call = try BlockedRequestMatchTests.agyEditCall()
        store.update(transcript: Self.agyTranscript(open: [call], status: .awaitingApproval))
        store.update(activity: .idle)
        await store.refresh()
        await store.perform(.choose(ordinal: 1))
        try #require(await pane.keys == [["1"]])

        store.displayedInputSessionChanged()
        store.update(transcript: Self.agyTranscript(open: [call], status: .awaitingApproval))
        await pane.show(edit)
        await store.refresh()

        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.request == call)
    }

    /// A dialog answered in the terminal or another client leaves its call
    /// open too, until agy writes the result, and agy can draw the next
    /// dialog first: a second edit of the same file. That card takes its
    /// own call, so its answer is kept under that call, and the line the
    /// screen cut never shows the first call's change.
    @Test func anAgyCallAnsweredInTheTerminalNeverStandsInForTheNextDialog() async throws {
        let date = try BlockedRequestMatchTests.agyEditCall()
        let fig = Self.agyCall("agy:24:tool:1", "edit_file", .fileEdit, date.summary)
        let pane = FakePane(try ScreenFixture.screen("agy-47-perm-file-edit-default-120x40"))
        await pane.react(to: ["1"], with: try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        let store = Self.store(.agy, pane: pane)
        store.update(transcript: Self.agyTranscript(open: [date, fig], status: .awaitingApproval))
        store.update(activity: .idle)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(card.request?.callID == "agy:24:tool:0")

        // Answered in the terminal: the next edit's dialog, its added line
        // cut at the screen's edge.
        let cut = "fig " + String(repeating: "x", count: 120)
        await pane.show(try Self.agyEdit("agy-47-perm-file-edit-default-120x40", width: 120, adding: cut))
        await store.refresh()
        guard case .card(let next) = store.content else {
            Issue.record("Expected the next card, got \(store.content)")
            return
        }
        #expect(next.dialog.subject.changesAreCut)
        #expect(next.request?.callID == "agy:24:tool:1")
        #expect(BlockedRequestMatch.agyChanges(on: next.dialog, call: next.request) == Array(next.dialog.body.dropFirst()))

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        #expect(store.history.calls == ["agy:24:tool:1": .allowed])
    }

    /// A read can miss a dialog that still waits: it fails, or catches a
    /// redraw without the dialog or with one Heeler can't read, or the pane
    /// was resized and cut the dialog's changed line at its new edge. None
    /// of these lets the next call take the dialog's card, and a call left
    /// out of another dialog's card takes its own dialog again.
    @Test func aWaitingAgyCallKeepsItsDialogThroughReadsThatMissIt() async throws {
        let path = "/Users/developer/projects/fruits/fruits.txt"
        let line = "date and a line long enough to be cut at forty columns"
        let wide = try Self.agyEdit("agy-47-perm-file-edit-default-120x40", width: 120, adding: line)
        let narrow = try Self.agyEdit("agy-48-perm-file-edit-default-40x30", width: 40, adding: line)
        let next = try Self.agyEdit("agy-47-perm-file-edit-default-120x40", width: 120, adding: "fig")
        let text = try ScreenFixture.text("agy-47-perm-file-edit-default-120x40")
        try #require(text.contains("Pending edit"))
        let unknown = ANSIScreenDecoder.decode(text.replacingOccurrences(of: "Pending edit", with: "Pending edits"))
        let pane = FakePane(wide)
        let store = Self.store(.agy, pane: pane)
        let first = "agy:24:tool:0"
        let second = "agy:24:tool:1"
        store.update(
            transcript: Self.agyTranscript(
                open: [Self.agyCall(first, "edit_file", .fileEdit, path), Self.agyCall(second, "edit_file", .fileEdit, path)],
                status: .awaitingApproval))
        store.update(activity: .idle)
        func shownCall(_ screen: ANSIScreen) async -> String? {
            await pane.show(screen)
            await store.refresh()
            guard case .card(let card) = store.content else { return nil }
            return card.request?.callID
        }
        #expect(await shownCall(wide) == first)

        let shown = store.content
        await pane.failReads(true)
        await store.refresh()
        await pane.failReads(false)
        #expect(store.content == shown)
        #expect(await shownCall(wide) == first)

        await pane.show(try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        await store.refresh()
        #expect(store.content == .none)
        #expect(await shownCall(wide) == first)

        await pane.show(unknown)
        await store.refresh()
        guard case .generic = store.content else {
            Issue.record("Expected the generic card, got \(store.content)")
            return
        }
        #expect(await shownCall(wide) == first)

        #expect(await shownCall(narrow) == first)
        guard case .card(let resized) = store.content else { return }
        #expect(resized.dialog.subject.changesAreCut)
        let whole = try #require(AgyDialogParser.parse(wide).dialog)
        #expect(resized.dialog.fingerprint != whole.fingerprint)
        #expect(await shownCall(wide) == first)

        #expect(await shownCall(next) == second)
        #expect(await shownCall(wide) == first)
    }

    /// A call keeps the read of its dialog that cut the least: read at 40
    /// columns and then at 62, both cutting the added line, its card keeps
    /// the wider read. Answered in the terminal, the next edit's dialog,
    /// whose line differs past the 40-column cut, takes its own call.
    @Test func anAgyCallKeepsTheReadOfItsDialogThatCutTheLeast() async throws {
        let path = "/Users/developer/projects/fruits/fruits.txt"
        let line = "date and a line long enough to be cut at forty columns and at sixty-two"
        let narrow = try Self.agyEdit("agy-48-perm-file-edit-default-40x30", width: 40, adding: line)
        let wider = try Self.agyEdit("agy-48-perm-file-edit-default-62x41", width: 62, adding: line)
        let next = try Self.agyEdit(
            "agy-48-perm-file-edit-default-62x41", width: 62,
            adding: line.replacingOccurrences(of: "forty", with: "fifty"))
        let pane = FakePane(narrow)
        let store = Self.store(.agy, pane: pane)
        let first = "agy:24:tool:0"
        let second = "agy:24:tool:1"
        store.update(
            transcript: Self.agyTranscript(
                open: [Self.agyCall(first, "edit_file", .fileEdit, path), Self.agyCall(second, "edit_file", .fileEdit, path)],
                status: .awaitingApproval))
        store.update(activity: .idle)
        func shownCall(_ screen: ANSIScreen) async -> String? {
            await pane.show(screen)
            await store.refresh()
            guard case .card(let card) = store.content else { return nil }
            return card.request?.callID
        }

        #expect(await shownCall(narrow) == first)
        #expect(await shownCall(wider) == first)
        guard case .card(let resized) = store.content else { return }
        #expect(resized.dialog.subject.changesAreCut)

        #expect(await shownCall(next) == second)
        #expect(await shownCall(wider) == first)
    }

    /// An answer the card sent that showed no effect may still land, so
    /// its call keeps the dialog's card while it stays, and the next
    /// dialog takes its own call once it shows.
    @Test func anAgyAnswerThatShowedNoEffectKeepsItsCallOnItsDialogAlone() async throws {
        let path = "/Users/developer/projects/fruits/fruits.txt"
        let pane = FakePane(try ScreenFixture.screen("agy-47-perm-file-edit-default-120x40"))
        let store = Self.store(.agy, pane: pane)
        store.update(
            transcript: Self.agyTranscript(
                open: [
                    Self.agyCall("agy:24:tool:0", "edit_file", .fileEdit, path),
                    Self.agyCall("agy:24:tool:1", "edit_file", .fileEdit, path),
                ],
                status: .awaitingApproval))
        store.update(activity: .idle)
        await store.refresh()

        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        #expect(store.progress == .unconfirmed)
        await store.refresh()
        guard case .card(let waiting) = store.content else {
            Issue.record("Expected the card, got \(store.content)")
            return
        }
        #expect(waiting.request?.callID == "agy:24:tool:0")

        await pane.show(try Self.agyEdit("agy-47-perm-file-edit-default-120x40", width: 120, adding: "fig"))
        await store.refresh()
        #expect(store.progress == .ready)
        guard case .card(let next) = store.content else {
            Issue.record("Expected the next card, got \(store.content)")
            return
        }
        #expect(next.request?.callID == "agy:24:tool:1")
    }

    /// Skip on the form's second page goes out on the second page: the
    /// first question gets its digit, never Esc, and Esc on the last page
    /// submits the set (agy-46 records the season `(skipped)`).
    @Test func anAgyFormSkipsTheLaterPageItWasTappedOn() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-44-ask-question-multi-120x40"))
        await pane.react(to: ["2"], with: try ScreenFixture.screen("agy-45-ask-question-multi-q2-120x40"))
        await pane.react(to: ["esc"], with: try ScreenFixture.screen("agy-46-ask-question-multi-after-esc-120x40"))
        let store = try await Self.agyColorAndSeasonForm(on: pane)

        await store.submit([.option(1), .skipped])

        #expect(await pane.keys == [["2"], ["esc"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
        #expect(store.content == .none)
    }

    /// A skipped first page sends Esc there, checks the second page shows,
    /// then answers it.
    @Test func anAgyFormSkipsItsFirstPageInTurn() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-44-ask-question-multi-120x40"))
        await pane.react(to: ["esc"], with: try ScreenFixture.screen("agy-45-ask-question-multi-q2-120x40"))
        await pane.react(to: ["1"], with: try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        let store = try await Self.agyColorAndSeasonForm(on: pane)

        await store.submit([.skipped, .option(0)])

        #expect(await pane.keys == [["esc"], ["1"]])
        #expect(store.progress == .ready)
        #expect(store.notice == nil)
    }

    /// herdr reports agy's trust prompt idle at 40 columns, before agy
    /// reports a session; clearly parsed non-trust dialogs (such as a file
    /// edit) are also kept instead of discarded, while unrecognized screens
    /// and idle boxes still read as none.
    @Test func anIdleAgyAwaitingItsSessionKeepsParsedDialogsAndIgnoresNonDialogs() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-12-trust-prompt-no-selected-40x30"))
        let store = Self.store(.agy, pane: pane)
        store.update(activity: .idle)
        store.update(awaitingSession: true)

        await store.refresh()

        guard case .card(let card) = store.content else {
            Issue.record("Expected the trust card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .agyWorkspaceTrust)

        await pane.show(try ScreenFixture.screen("agy-47-perm-file-edit-default-120x40"))
        await store.refresh()
        guard case .card(let editCard) = store.content else {
            Issue.record("Expected a clearly parsed non-trust dialog while awaiting session, got \(store.content)")
            return
        }
        #expect(editCard.dialog.kind == .agyFileEdit)

        await pane.show(try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        await store.refresh()
        #expect(store.content == .none)

        store.update(awaitingSession: false)
        let reads = await pane.reads
        await store.refresh()
        #expect(await pane.reads == reads)
    }

    // MARK: The Composer's place

    /// herdr reports Blocked a read before its card can show. The card's
    /// place is taken at once, so the Composer never shows over agy's trust
    /// prompt while Chat reads it.
    @Test func aBlockedAgentsCardTakesTheComposersPlaceBeforeItsFirstRead() async throws {
        let screen = try ScreenFixture.screen("agy-00-trust-prompt-191x49")
        let gate = ScriptedTransportCallGate()
        let store = BlockedCardStore(
            program: .agy,
            io: BlockedScreenIO(
                readScreen: {
                    await gate.waitUntilOpen()
                    return screen
                },
                sendKeys: { _ in }, paste: { _ in }),
            clock: ManualClock().clock)
        #expect(!store.replacesComposer)

        store.update(activity: .blocked)
        #expect(store.replacesComposer)
        let read = Task { await store.refresh() }
        await gate.waitForEntry()
        #expect(store.content == .none)
        #expect(store.replacesComposer)

        await gate.open()
        await read.value
        guard case .card(let card) = store.content else {
            Issue.record("Expected the trust card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .agyWorkspaceTrust)

        store.update(activity: .idle)
        #expect(store.content == .none)
        #expect(!store.replacesComposer)
    }

    /// An idle Agent read for its trust prompt keeps the Composer until the
    /// card shows: most such reads find no dialog.
    @Test func anIdleAgentAwaitingItsSessionKeepsTheComposerUntilItsTrustRead() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-12-trust-prompt-no-selected-40x30"))
        let store = Self.store(.agy, pane: pane)
        store.update(activity: .idle)
        store.update(awaitingSession: true)
        #expect(!store.replacesComposer)

        await store.refresh()

        guard case .card(let card) = store.content else {
            Issue.record("Expected the trust card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .agyWorkspaceTrust)
        #expect(store.replacesComposer)
    }

    /// herdr 0.9.5 reports a typed agy neither idle nor Blocked for about
    /// 3 s after it draws its trust prompt. Awaiting its session, such an
    /// agy is read at once, and the card's place shows Chat reading until
    /// that read decides: here the trust card, which stays as herdr reports
    /// Blocked.
    @Test func anAgyWithoutAStatusTakesTheComposersPlaceUntilItsFirstRead() async throws {
        let gate = ScriptedTransportCallGate()
        let store = Self.agyReading(try ScreenFixture.screen("agy-00-trust-prompt-191x49"), after: gate)
        #expect(!store.replacesComposer)

        store.update(awaitingSession: true)
        #expect(store.replacesComposer)
        let read = Task { await store.refresh() }
        await gate.waitForEntry()
        #expect(store.content == .none)
        #expect(store.replacesComposer)

        await gate.open()
        await read.value
        guard case .card(let card) = store.content else {
            Issue.record("Expected the trust card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .agyWorkspaceTrust)
        #expect(store.replacesComposer)

        store.update(activity: .blocked)
        guard case .card = store.content else {
            Issue.record("Expected the trust card to stay, got \(store.content)")
            return
        }
    }

    /// The first read that finds no trust prompt gives the Composer back,
    /// as one that fails does, and an agy that stays without a status keeps
    /// it, read on for its trust prompt.
    @Test(arguments: [false, true])
    func anAgyWithoutAStatusGetsTheComposerBackFromItsFirstRead(failing: Bool) async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        await pane.failReads(failing)
        let store = Self.store(.agy, pane: pane)
        store.update(awaitingSession: true)
        #expect(store.replacesComposer)

        await store.refresh()
        #expect(store.content == .none)
        #expect(!store.replacesComposer)
        await store.refresh()
        #expect(!store.replacesComposer)

        await pane.failReads(false)
        await pane.show(try ScreenFixture.screen("agy-00-trust-prompt-191x49"))
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected the trust card, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .agyWorkspaceTrust)
    }

    /// A first read that hangs gives the Composer back at its limit, here
    /// with its Chat hidden while it hangs, as after switching Agents.
    @Test func aFirstReadThatHangsGivesTheComposerBackAtItsLimit() async throws {
        let manual = ManualClock()
        let gate = ScriptedTransportCallGate()
        let store = Self.agyReading(try ScreenFixture.screen("agy-02-idle-empty-120x40"), after: gate, clock: manual)
        store.update(awaitingSession: true)
        store.show()
        await gate.waitForEntry()
        let limit = BlockedCardStore.Timing().firstUnknownRead
        await manual.untilParked(for: limit)
        store.hide()
        #expect(store.replacesComposer)

        manual.advance(limit)
        var budget = PollBudget(.seconds(5))
        while store.replacesComposer, budget.hasTimeLeft {
            await Task.yield()
            budget.charge()
        }
        #expect(!store.replacesComposer)
        await gate.open()
    }

    /// A status or a session ends the read's sign: idle keeps the Composer
    /// until a card shows, and Blocked has its own.
    @Test(arguments: ["idle", "working", "session"])
    func anAgyThatGetsAStatusOrSessionEndsTheReadingSign(change: String) {
        let store = Self.agyReading(ANSIScreen(rows: []), after: nil)
        store.update(awaitingSession: true)
        #expect(store.replacesComposer)

        switch change {
        case "idle": store.update(activity: .idle)
        case "working": store.update(activity: .working)
        default: store.update(awaitingSession: false)
        }

        #expect(!store.replacesComposer)
    }

    /// Only agy: the evidence shows no other program reported without a
    /// status on its trust prompt.
    @Test(arguments: [ChatProgram.codex, .claude, .grok])
    func anotherProgramWithoutAStatusKeepsTheComposer(program: ChatProgram) async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-00-trust-prompt-191x49"))
        let store = Self.store(program, pane: pane)
        store.update(awaitingSession: true)

        #expect(!store.replacesComposer)
        await store.refresh()
        #expect(await pane.reads == 0)
    }

    // MARK: The read an answer starts from

    /// agy's trust prompt Blocked with No, exit focused, its card shown, and the
    /// screen Enter brings.
    private static func agyTrustCard(on pane: FakePane) async throws -> BlockedCardStore {
        await pane.react(to: ["enter"], with: try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        let store = Self.store(.agy, pane: pane)
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected agy's trust card, got \(store.content)")
            return store
        }
        #expect(card.dialog.kind == .agyWorkspaceTrust)
        return store
    }

    /// On a core, the read an answer starts from is an observe attach whose first
    /// paint can miss its timeout over a slow link, as No, exit's first tap did. That
    /// read is tried once more, and the answer goes.
    @Test func anAnswerWhoseFirstReadFailsReadsOnceMore() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-11-trust-prompt-no-selected-62x41"))
        let store = try await Self.agyTrustCard(on: pane)
        let reads = await pane.reads
        await pane.failNextReads(1)

        await store.perform(.choose(ordinal: 2))

        #expect(await pane.keys == [["enter"]])
        #expect(store.notice == nil)
        #expect(await pane.reads > reads + 1)
    }

    /// A second failed read refuses the answer as before, with no key sent.
    @Test func anAnswerWhoseReadFailsTwiceSendsNothing() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-11-trust-prompt-no-selected-62x41"))
        let store = try await Self.agyTrustCard(on: pane)
        let reads = await pane.reads
        await pane.failNextReads(2)

        await store.perform(.choose(ordinal: 2))

        #expect(await pane.keys.isEmpty)
        #expect(store.notice == "Kevin couldn't read the Agent's screen, so nothing was sent.")
        #expect(await pane.reads == reads + 2)
        #expect(store.progress == .ready)
        guard case .card = store.content else {
            Issue.record("Expected the trust card to stay, got \(store.content)")
            return
        }
    }

    /// A form's answers start from the same read.
    @Test func aFormWhoseFirstReadFailsReadsOnceMore() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-44-ask-question-multi-120x40"))
        await pane.react(to: ["2"], with: try ScreenFixture.screen("agy-45-ask-question-multi-q2-120x40"))
        await pane.react(to: ["esc"], with: try ScreenFixture.screen("agy-46-ask-question-multi-after-esc-120x40"))
        let store = try await Self.agyColorAndSeasonForm(on: pane)
        await pane.failNextReads(1)

        await store.submit([.option(1), .skipped])

        #expect(await pane.keys == [["2"], ["esc"]])
        #expect(store.notice == nil)

        let refused = FakePane(try ScreenFixture.screen("agy-44-ask-question-multi-120x40"))
        let again = try await Self.agyColorAndSeasonForm(on: refused)
        await refused.failNextReads(2)

        await again.submit([.option(1), .skipped])

        #expect(await refused.keys.isEmpty)
        #expect(again.notice == "Kevin couldn't read the Agent's screen, so nothing was sent.")
    }

    /// An agy store whose reads show `screen` once `gate`, if any, opens,
    /// with sleeps that wait for `clock` to advance.
    private static func agyReading(
        _ screen: ANSIScreen, after gate: ScriptedTransportCallGate?, clock: ManualClock = ManualClock()
    ) -> BlockedCardStore {
        BlockedCardStore(
            program: .agy,
            io: BlockedScreenIO(
                readScreen: {
                    await gate?.waitUntilOpen()
                    return screen
                },
                sendKeys: { _ in }, paste: { _ in }),
            clock: BlockedCardClock(now: clock.clock.now, sleep: clock.parkedSleep(for:)))
    }

    // MARK: Antigravity CLI's turn end

    /// herdr reports agy idle on a multi-select page whose hint row the
    /// screen cuts and on a file edit, and the transcript shows the call
    /// only a poll later. The turn's end reads the screen, so the card
    /// shows without the call, keeps showing through a transcript still
    /// without it, and the dialog going ends the reads.
    @Test func aDialogAgyReportsIdleShowsAtItsTurnEnd() async throws {
        let expected: [String: BlockedDialogKind] = [
            "agy-113-ask-question-multiselect-q1-of-2-62x41": .agyQuestion,
            "agy-47-perm-file-edit-default-120x40": .agyFileEdit,
        ]
        for (stem, kind) in expected {
            let pane = FakePane(try ScreenFixture.screen(stem))
            let store = Self.store(.agy, pane: pane)
            store.update(activity: .working)
            store.update(activity: .idle)

            await store.refresh()

            guard case .card(let card) = store.content else {
                Issue.record("Expected \(stem)'s card, got \(store.content)")
                continue
            }
            #expect(card.dialog.kind == kind)
            #expect(card.request == nil)

            store.update(transcript: Self.agyTranscript(open: [], status: .running))
            await store.refresh()
            guard case .card = store.content else {
                Issue.record("Expected \(stem)'s card to stay, got \(store.content)")
                continue
            }

            await pane.show(try ScreenFixture.screen("agy-02-idle-empty-120x40"))
            await store.refresh()
            #expect(store.content == .none)
            let reads = await pane.reads
            await store.refresh()
            #expect(await pane.reads == reads, "\(stem)")
        }
    }

    /// A turn that ends at agy's input box costs one read.
    @Test func aPlainAgyTurnEndReadsTheScreenOnce() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        let store = Self.store(.agy, pane: pane)
        store.update(activity: .working)
        store.update(activity: .idle)

        await store.refresh()
        await store.refresh()

        #expect(await pane.reads == 1)
        #expect(store.content == .none)
        #expect(!store.replacesComposer)
    }

    /// A turn-end read that fails is still the one read. Once its card shows,
    /// a failed read keeps it and reads on, until a read shows the dialog gone.
    @Test func aFailedTurnEndReadEndsTheReadsUnlessACardShows() async throws {
        let pane = FakePane(try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        await pane.failReads(true)
        let store = Self.store(.agy, pane: pane)
        store.update(activity: .working)
        store.update(activity: .idle)

        await store.refresh()
        await store.refresh()

        #expect(await pane.reads == 1)
        #expect(store.content == .none)
        #expect(!store.replacesComposer)

        let edit = FakePane(try ScreenFixture.screen("agy-47-perm-file-edit-default-120x40"))
        let shown = Self.store(.agy, pane: edit)
        shown.update(activity: .working)
        shown.update(activity: .idle)
        await shown.refresh()
        guard case .card = shown.content else {
            Issue.record("Expected the file edit's card, got \(shown.content)")
            return
        }
        await edit.failReads(true)
        await shown.refresh()
        guard case .card = shown.content else {
            Issue.record("Expected the card to stay through a failed read, got \(shown.content)")
            return
        }
        await edit.failReads(false)
        await edit.show(try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        await shown.refresh()
        #expect(shown.content == .none)
        await shown.refresh()
        #expect(await edit.reads == 3)
    }

    /// A dialog Heeler can't name shows no card at a turn's end: only a
    /// Blocked agy gets the generic one.
    @Test func anUnknownScreenAtAgysTurnEndShowsNoCard() async throws {
        let pane = FakePane(
            ScreenFixture.synthetic([
                "\(SGR.reset)\(SGR.bold)\u{1B}[38;5;3mSubagent\(SGR.reset)",
                "\(SGR.reset)\u{1B}[38;5;8m" + String(repeating: "─", count: 62) + SGR.reset,
                "",
                "\(SGR.bold)Allow this subagent to start?\(SGR.reset)",
                "\(SGR.reset)\u{1B}[38;5;12m> 1. Yes\(SGR.reset)",
                "  2. No",
                "",
                "  \(SGR.bold)\u{1B}[38;5;12m↑/↓\(SGR.reset)\u{1B}[38;5;8m Navigate\(SGR.reset)",
                "\(SGR.reset)\u{1B}[38;5;8mesc to cancel\(SGR.reset)",
            ]))
        let store = Self.store(.agy, pane: pane)
        store.update(activity: .working)
        store.update(activity: .idle)

        await store.refresh()
        await store.refresh()

        #expect(store.content == .none)
        #expect(await pane.reads == 1)
    }

    /// Working or Blocked to idle reads agy once so an active prompt is not
    /// left unread; unknown to idle without show() and other programs do not.
    @Test func noOtherChangeReadsAtATurnEnd() async throws {
        let edit = try ScreenFixture.screen("agy-47-perm-file-edit-default-120x40")
        let answered = FakePane(edit)
        let afterBlocked = Self.store(.agy, pane: answered)
        afterBlocked.update(activity: .blocked)
        afterBlocked.update(activity: .idle)
        await afterBlocked.refresh()
        #expect(await answered.reads == 1)
        if case .card(let card) = afterBlocked.content {
            #expect(card.dialog.kind == .agyFileEdit)
        } else {
            Issue.record("Expected blocked -> idle to read active agy prompt, got \(afterBlocked.content)")
        }

        let started = FakePane(edit)
        let unknownToIdle = Self.store(.agy, pane: started)
        unknownToIdle.update(activity: .idle)
        await unknownToIdle.refresh()
        #expect(await started.reads == 0)

        let codex = FakePane(edit)
        let codexStore = Self.store(.codex, pane: codex)
        codexStore.update(activity: .working)
        codexStore.update(activity: .idle)
        await codexStore.refresh()
        #expect(await codex.reads == 0)
    }

    // MARK: Helpers

    private static let openCodeBlockedNote =
        "OpenCode reports Blocked, but its screen shows no question. This usually means the model request failed. "
        + "Check the terminal."

    private static let fruit = FakeQuestionTUI.Question(
        header: "fruit", text: "Pick a fruit", options: ["apple", "pear", "plum"])

    private static func ompAsk(_ id: String, _ questions: [FakeQuestionTUI.Question]) -> ChatPendingRequest {
        ChatPendingRequest(
            entryID: ChatEntryID(id), callID: id, kind: .question, toolName: "ask",
            summary: questions.first?.text ?? "",
            questions: questions.map {
                ChatQuestion(id: $0.header, text: $0.text, options: $0.options.map { ChatQuestion.Option(label: $0) })
            })
    }

    private static func store(_ tui: FakeQuestionTUI) -> BlockedCardStore {
        BlockedCardStore(
            program: tui.program,
            io: BlockedScreenIO(
                readScreen: { await tui.read() },
                sendKeys: { await tui.send($0) },
                paste: { await tui.paste($0) }),
            clock: ManualClock().clock)
    }

    private static func grokCommand(_ id: String, _ command: String) -> ChatPendingRequest {
        ChatPendingRequest(
            entryID: ChatEntryID(id), callID: id, kind: .command, toolName: "run_terminal_command", summary: command)
    }

    /// A subagent's spawn while its card waits: its title is the
    /// description the card asks about.
    private static func grokSpawn(_ id: String, _ description: String) -> ChatPendingRequest {
        ChatPendingRequest(
            entryID: ChatEntryID(id), callID: id, kind: .agent, toolName: "spawn_subagent", summary: description)
    }

    private static func ompBash(_ id: String, _ command: String) -> ChatPendingRequest {
        ChatPendingRequest(entryID: ChatEntryID(id), callID: id, kind: .command, toolName: "bash", summary: command)
    }

    private static func openCodeRead(_ id: String, _ path: String) -> ChatPendingRequest {
        ChatPendingRequest(entryID: ChatEntryID(id), callID: id, kind: .fileRead, toolName: "read", summary: path)
    }

    private static func store(
        _ program: ChatProgram,
        pane: FakePane,
        clock: ManualClock = ManualClock(),
        recordAnswer: (@Sendable (BlockedAnswerKind) async -> Void)? = nil
    ) -> BlockedCardStore {
        BlockedCardStore(
            program: program,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { await pane.send($0) },
                paste: { await pane.paste($0) },
                recordAnswer: recordAnswer),
            clock: clock.clock)
    }

    // MARK: A tap and the screen

    private static func approval(
        _ stem: String, call: String
    ) async throws -> (store: BlockedCardStore, pane: FakePane, card: BlockedCard) {
        let screen = try ScreenFixture.screen(stem)
        let command = try #require(ClaudeDialogParser.parse(screen).dialog?.subject.command)
        let pane = FakePane(screen)
        let store = Self.store(.claude, pane: pane)
        store.update(transcript: Self.transcript(pending: [Self.bash(call, command)]))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            throw TransportError.channelFailed(detail: "\(stem) shows \(store.content)")
        }
        try #require(card.request?.callID == call)
        return (store, pane, card)
    }

    /// The conversation still has call A open, and the card the user taps
    /// shows it, while the Agent's screen asks about B. Whether the store
    /// has read B yet or not, B gets no key.
    @Test(arguments: [false, true])
    func aTapOnCallAsCardNeverAnswersDialogB(storeHasReadB: Bool) async throws {
        let (store, pane, tapped) = try await Self.approval("claude-30-par-first", call: "toolu_a")
        await pane.show(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        if storeHasReadB { await store.refresh() }

        await store.perform(.choose(ordinal: 1), shownCard: tapped)

        #expect(await pane.keys.isEmpty)
        #expect(store.notice == BlockedCardStore.changedMessage)
        guard case .card(let current) = store.content else {
            Issue.record("Expected B's card, got \(store.content)")
            return
        }
        #expect(!current.dialog.fingerprint.matches(tapped.dialog.fingerprint))
        #expect(current.request == nil)
        await store.perform(.choose(ordinal: 1), shownCard: current)
        #expect(await pane.keys == [["1"]])
    }

    enum NextCommand: CaseIterable { case read, unread, asTheKeyGoes }

    /// OpenCode shows a command or the rule `Always allow` would save for it,
    /// so a read of one command can agree with a read of the next.
    @Test(arguments: NextCommand.allCases, [false, true])
    func aTapOnOneOpenCodeCommandNeverAnswersTheNext(next: NextCommand, usesKeyPad: Bool) async throws {
        let rule = try ScreenFixture.screen("opencode-28-permission-shell-right1-180")
        let command = try ScreenFixture.screen("opencode-29-permission-shell-next-180")
        let pane = FakePane(rule)
        var io = BlockedScreenIO(
            readScreen: { try await pane.read() }, sendKeys: { await pane.send($0) }, paste: { await pane.paste($0) })
        if next == .asTheKeyGoes {
            let changedMessage = BlockedCardStore.changedMessage
            io.typeWhileShowing = { typing, verify in
                await pane.show(command)
                guard try await verify(pane.read()), case .keys(let keys) = typing else {
                    throw HerdrCoreChatTyping.Refusal(message: changedMessage)
                }
                await pane.send(keys)
            }
        }
        let store = BlockedCardStore(program: .opencode, io: io, clock: ManualClock().clock)
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let tapped) = store.content else {
            Issue.record("Expected the rule's card, got \(store.content)")
            return
        }
        let asked = try #require(BlockedDialogParser.parse(command, program: .opencode).dialog)
        try #require(tapped.dialog.fingerprint.matches(asked.fingerprint))
        if next != .asTheKeyGoes { await pane.show(command) }
        if next == .read { await store.refresh() }

        if usesKeyPad {
            await store.sendKeys(["enter"], on: tapped.dialog.fingerprint)
        } else {
            await store.perform(.choose(ordinal: 1), shownCard: tapped)
        }

        #expect(await pane.keys.isEmpty)
        #expect(store.notice == BlockedCardStore.changedMessage)
    }

    /// The next call can draw a dialog just like the last one's.
    @Test func aTapOnOneCallsCardNeverAnswersTheSameDialogForTheNext() async throws {
        let (store, pane, tapped) = try await Self.approval("claude-02-c1-bash-blocked", call: "toolu_a")
        var next = try #require(tapped.request)
        next.callID = "toolu_b"
        next.entryID = ChatEntryID("toolu_b")
        store.update(transcript: Self.transcript(pending: [next]))

        await store.perform(.choose(ordinal: 1), shownCard: tapped)
        await store.perform(.choose(ordinal: 1), shownCard: tapped)

        #expect(await pane.keys.isEmpty)
        #expect(store.notice == BlockedCardStore.changedMessage)
        guard case .card(let current) = store.content else {
            Issue.record("Expected the next call's card, got \(store.content)")
            return
        }
        #expect(current.request?.callID == "toolu_b")
        await store.perform(.choose(ordinal: 1), shownCard: current)
        #expect(await pane.keys == [["1"]])
    }

    /// A failed read and a screen without a dialog both leave the open call
    /// to read, and no way to send a key on its word.
    @Test(arguments: [false, true])
    func anUnreadableScreenShowsTheOpenCallsAndTakesNoKeys(readFails: Bool) async throws {
        let (_, _, tapped) = try await Self.approval("claude-02-c1-bash-blocked", call: "toolu_a")
        let call = try #require(tapped.request)
        let pane = FakePane(ScreenFixture.synthetic(["", "redrawing", ""]))
        await pane.failReads(readFails)
        let clock = ManualClock()
        let store = Self.store(.claude, pane: pane, clock: clock)
        store.update(transcript: Self.transcript(pending: [call]))
        store.update(activity: .blocked)
        #expect(store.unreadRequests.isEmpty)
        clock.advance(.seconds(2))
        await store.refresh()

        #expect(store.content == .unreadable)
        #expect(store.unreadRequests == [call])
        await store.perform(.choose(ordinal: 1), shownCard: tapped)
        await store.perform(.choose(ordinal: 1))
        await store.press(number: 1)
        await store.sendKeys(["enter"])
        #expect(await pane.keys.isEmpty)
        #expect(store.notice == "Kevin couldn't read the Agent's screen, so nothing was sent.")

        store.update(transcript: Self.transcript(resolved: [call]))
        #expect(store.unreadRequests.isEmpty)
        #expect(store.content == .unreadable)
        await store.sendKeys(["enter"])
        #expect(await pane.keys.isEmpty)

        store.update(transcript: Self.transcript(pending: [call]))
        await pane.failReads(false)
        await pane.show(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
        await store.refresh()
        #expect(store.unreadRequests.isEmpty)
        guard case .card(let card) = store.content else {
            Issue.record("Expected the card back, got \(store.content)")
            return
        }
        #expect(card.request == call)
    }

    // MARK: After an answer

    private static func defaults(
        _ behavior: BlockedPostAnswerBehavior
    ) throws -> (defaults: UserDefaults, suite: String) {
        let suite = "blocked-jump-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(behavior.rawValue, forKey: BlockedPostAnswerBehavior.defaultsKey)
        return (defaults, suite)
    }

    /// Two Blocked Agents. Sleeps as long as the disarmed time park, so a
    /// test says when it has passed.
    @MainActor
    private struct JumpPair {
        let suite: String
        let firstPane: FakePane
        let first: BlockedCardStore
        let secondPane: FakePane
        let second: BlockedCardStore
        let secondClock = ManualClock()
        let focused = Counter()

        @MainActor final class Counter { var count = 0 }

        init(
            _ behavior: BlockedPostAnswerBehavior = .jumpToNextBlocked, second screen: ANSIScreen,
            pending: [ChatPendingRequest] = []
        ) async throws {
            let defaults: UserDefaults
            (defaults, suite) = try BlockedCardStoreTests.defaults(behavior)
            firstPane = FakePane(try ScreenFixture.screen("claude-02-c1-bash-blocked"))
            secondPane = FakePane(screen)
            first = Self.store(firstPane, clock: ManualClock(), defaults: defaults)
            second = Self.store(secondPane, clock: secondClock, defaults: defaults)
            second.update(transcript: BlockedCardStoreTests.transcript(pending: pending))
            for store in [first, second] { store.update(activity: .blocked) }
            await first.refresh()
            first.show()
            first.nextBlocked = { [second, focused] in
                BlockedJumpTarget(store: second) { focused.count += 1 }
            }
        }

        private static func store(_ pane: FakePane, clock: ManualClock, defaults: UserDefaults) -> BlockedCardStore {
            BlockedCardStore(
                program: .claude,
                io: BlockedScreenIO(
                    readScreen: { try await pane.read() }, sendKeys: { await pane.send($0) },
                    paste: { await pane.paste($0) }),
                clock: clock.parking(from: .milliseconds(600)), defaults: defaults)
        }

        func card(of store: BlockedCardStore) throws -> BlockedCard {
            guard case .card(let card) = store.content else {
                throw TransportError.channelFailed(detail: "no card: \(store.content)")
            }
            return card
        }

        func end() {
            first.end()
            second.end()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    enum JumpTarget: CaseIterable { case approval, form, generic }

    @Test(arguments: JumpTarget.allCases)
    func aDoubleTapAcrossAJumpSendsNothingToTheSecondAgent(target: JumpTarget) async throws {
        let screen =
            switch target {
            case .approval: try ScreenFixture.screen("claude-31-par-second")
            case .form: try ScreenFixture.screen("claude-08-c4-auq-q1")
            case .generic:
                ScreenFixture.synthetic(Self.genericClaudeRows(title: "Which database?", options: ["A", "B"]))
            }
        let pair = try await JumpPair(
            second: screen, pending: target == .form ? [QuestionFormTests.claudeRequest] : [])
        defer { pair.end() }
        await pair.firstPane.react(to: ["1"], with: try ScreenFixture.screen("claude-29-c3-after-immediate"))
        let second = pair.second
        // Chat had read the second Agent before, so its card is there at once.
        await second.refresh()
        second.show()
        try #require(await pair.secondClock.parks(for: .seconds(1)))

        await pair.first.perform(.choose(ordinal: 1), shownCard: try pair.card(of: pair.first))

        #expect(await pair.firstPane.keys == [["1"]])
        #expect(pair.focused.count == 1)
        #expect(second.isDisarmed && !second.takesAnswers && !second.canStop)
        if case .card(let card) = second.content {
            await second.perform(.choose(ordinal: 1), shownCard: card)
            await second.perform(.dismiss, shownCard: card)
            if var draft = second.formDraft(for: card) {
                draft.toggle(0)
                draft.go(to: 1)
                draft.choose(0)
                try #require(draft.answers != nil)
                await second.submit(draft, shownCard: card)
            }
        }
        await second.press(number: 1)
        await second.sendKeys(["enter"])
        #expect(await pair.secondPane.keys.isEmpty)

        try #require(await pair.secondClock.pass(.milliseconds(600)))
        try #require(await ScriptChat.reaches { !second.isDisarmed })
        guard target == .approval else { return }
        await second.perform(.choose(ordinal: 1), shownCard: try pair.card(of: second))
        #expect(await pair.secondPane.keys == [["1"]])
    }

    enum LateCard: CaseIterable { case beforeChat, afterNothing, afterUnreadable }

    /// The disarmed time is for a card the user can see: neither a card read
    /// before Chat shows nor a Chat still without one spends any of it.
    @Test(arguments: LateCard.allCases)
    func aCardThatShowsLateAfterAJumpStillStartsDisarmed(card: LateCard) async throws {
        let chatShowsFirst = card != .beforeChat
        let pair = try await JumpPair(second: try ScreenFixture.screen("claude-31-par-second"))
        defer { pair.end() }
        let (second, clock) = (pair.second, pair.secondClock)
        await pair.firstPane.react(to: ["1"], with: try ScreenFixture.screen("claude-29-c3-after-immediate"))
        await pair.first.perform(.choose(ordinal: 1), shownCard: try pair.card(of: pair.first))

        await pair.secondPane.failReads(chatShowsFirst)
        if chatShowsFirst { second.show() } else { await second.refresh() }
        if card == .afterUnreadable {
            clock.advance(.seconds(3))
            await second.refresh()
            try #require(await ScriptChat.reaches { second.content == .unreadable })
        }
        #expect(await !clock.pass(.milliseconds(600), within: .milliseconds(200)))
        #expect(second.isDisarmed)

        await pair.secondPane.failReads(false)
        if chatShowsFirst { await second.refresh() } else { second.show() }
        try #require(await clock.parks(for: .milliseconds(600)))
        await second.perform(.choose(ordinal: 1), shownCard: try pair.card(of: second))
        #expect(await pair.secondPane.keys.isEmpty)
    }

    enum NoJump: CaseIterable { case stays, noShownCard, declines, left, asksAgain, unanswered }

    @Test(arguments: NoJump.allCases)
    func onlyATappedFinalAnswerJumps(reason: NoJump) async throws {
        let pair = try await JumpPair(
            reason == .stays ? .stay : .jumpToNextBlocked, second: try ScreenFixture.screen("claude-31-par-second"))
        defer { pair.end() }
        let card = try pair.card(of: pair.first)
        let decline = try #require(card.dialog.options.first { $0.role == .decline }?.ordinal)
        let ordinal = reason == .declines ? decline : 1
        if reason != .unanswered {
            let after = reason == .asksAgain ? "claude-31-par-second" : "claude-29-c3-after-immediate"
            await pair.firstPane.react(to: ["\(ordinal)"], with: try ScreenFixture.screen(after))
        }
        if reason == .left { pair.first.hide() }

        await pair.first.perform(.choose(ordinal: ordinal), shownCard: reason == .noShownCard ? nil : card)

        #expect(await pair.firstPane.keys == [["\(ordinal)"]])
        #expect(pair.focused.count == 0)
        #expect(!pair.second.isDisarmed)
    }

    @Test(arguments: [ChatProgram.claude, .codex])
    func aSubmittedFormJumpsOnce(program: ChatProgram) async throws {
        let (defaults, suite) = try Self.defaults(.jumpToNextBlocked)
        defer { defaults.removePersistentDomain(forName: suite) }
        let isClaude = program == .claude
        let tui = FakeQuestionTUI(program, isClaude ? QuestionFormTests.claudeQuestions : QuestionFormTests.codexQuestions)
        let clock = ManualClock()
        let store = BlockedCardStore(
            program: program,
            io: BlockedScreenIO(
                readScreen: { await tui.read() }, sendKeys: { await tui.send($0) }, paste: { await tui.paste($0) }),
            clock: clock.parking(from: .seconds(1)), defaults: defaults)
        defer { store.end() }
        store.update(transcript: Self.transcript(
            pending: [isClaude ? QuestionFormTests.claudeRequest : QuestionFormTests.codexRequest]))
        store.update(activity: .blocked)
        await store.refresh()
        store.show()
        try #require(await clock.parks(for: .seconds(1)))
        var asked = 0
        store.nextBlocked = {
            asked += 1
            return nil
        }
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }

        await store.submit([isClaude ? .options([0]) : .option(0), .option(1)], shownCard: card)

        #expect(await tui.state == .submitted)
        #expect(asked == 1)
    }

    /// Where the Host gives a receipt, the answer took once a newer screen
    /// shows it. An answer that took after the card gave up on it is no
    /// moment to move the user.
    @Test(arguments: [true, false])
    func aReceiptedAnswerJumpsWhenTheScreenConfirmsIt(inTime: Bool) async throws {
        let (defaults, suite) = try Self.defaults(.jumpToNextBlocked)
        defer { defaults.removePersistentDomain(forName: suite) }
        let chat = try ScriptChat("claude-14-c4-review", afterSequence: 10, defaults: defaults)
        let store = chat.store
        defer { store.end() }
        store.show()
        try await chat.tick()
        guard case .card(let review) = store.content else {
            Issue.record("Expected the review, got \(store.content)")
            return
        }
        let submit = try #require(review.dialog.options.first { $0.role == .submit })
        var asked = 0
        store.nextBlocked = {
            asked += 1
            return nil
        }
        await store.perform(.choose(ordinal: submit.ordinal), shownCard: review)
        let receipt = try #require(store.delivery)
        #expect(receipt.phase == .sent)
        #expect(asked == 0)
        if !inTime {
            chat.clock.advance(.seconds(5))
            try #require(await ScriptChat.reaches { receipt.phase == .notDelivered })
        }

        await chat.pane.show(try ScriptChat.screen("claude-01-ready", stamp: chat.stamp, sequence: 12))
        try await chat.tick()

        #expect(store.delivery == nil)
        #expect(asked == (inTime ? 1 : 0))
    }

    @Test func answerKindClassifiesRecognizedAndGenericOptionsThreeWays() async throws {
        // 1. Recognized dialog: approve -> .answer, decline -> .decline, dismiss -> .decline,
        // unknown ordinal -> .unknown, intermediate page turn -> .unknown.
        let bashDialog = try #require(
            BlockedDialogParser.parse(try ScreenFixture.screen("claude-02-c1-bash-blocked"), program: .claude).dialog)
        let approvePlan = try DialogActionPlanner.plan(.choose(ordinal: 1), for: bashDialog)
        let declineOrdinal = try #require(bashDialog.options.first { $0.role == .decline }?.ordinal)
        let declinePlan = try DialogActionPlanner.plan(.choose(ordinal: declineOrdinal), for: bashDialog)
        let dismissPlan = try DialogActionPlanner.plan(.dismiss, for: bashDialog)
        #expect(BlockedCardStore.answerKind(.choose(ordinal: 1), on: bashDialog, plan: approvePlan) == .answer)
        #expect(
            BlockedCardStore.answerKind(.choose(ordinal: declineOrdinal), on: bashDialog, plan: declinePlan) == .decline)
        #expect(BlockedCardStore.answerKind(.dismiss, on: bashDialog, plan: dismissPlan) == .decline)
        #expect(BlockedCardStore.answerKind(.choose(ordinal: 99), on: bashDialog, plan: approvePlan) == .unknown)

        let ompApproval = try #require(
            BlockedDialogParser.parse(try ScreenFixture.screen("omp-24-approval-a-dialog"), program: .omp).dialog)
        let ompDismiss = try DialogActionPlanner.plan(.dismiss, for: ompApproval)
        #expect(BlockedCardStore.answerKind(.dismiss, on: ompApproval, plan: ompDismiss) == .decline)

        let grokCancel = try #require(
            BlockedDialogParser.parse(try ScreenFixture.screen("grok-16-subagent-panel"), program: .grok).dialog)
        let grokCancelPlan = try DialogActionPlanner.plan(.choose(ordinal: 1), for: grokCancel)
        #expect(BlockedCardStore.answerKind(.choose(ordinal: 1), on: grokCancel, plan: grokCancelPlan) == .decline)

        let codexPageOne = try #require(
            BlockedDialogParser.parse(try ScreenFixture.screen("codex-04-x3-q1"), program: .codex).dialog)
        let pageOnePlan = try DialogActionPlanner.plan(.choose(ordinal: 1), for: codexPageOne)
        #expect(BlockedCardStore.answerKind(.choose(ordinal: 1), on: codexPageOne, plan: pageOnePlan) == .unknown)

        // Saving an Oh My Pi option note leaves the form open, still blocked.
        let ompNoteOpen = try #require(
            BlockedDialogParser.parse(try ScreenFixture.screen("omp-47-html-form-note-a-open"), program: .omp).dialog)
        let saveNote = DialogAction.amend(ordinal: 1, note: "Start with the parser")
        let saveNotePlan = try DialogActionPlanner.plan(saveNote, for: ompNoteOpen)
        #expect(BlockedCardStore.answerKind(saveNote, on: ompNoteOpen, plan: saveNotePlan) == .unknown)
        let ompNoteTyped = try #require(
            BlockedDialogParser.parse(try ScreenFixture.screen("omp-47-html-form-note-b-typed"), program: .omp).dialog)
        let keepTypedPlan = try DialogActionPlanner.plan(.choose(ordinal: 1), for: ompNoteTyped)
        #expect(BlockedCardStore.answerKind(.choose(ordinal: 1), on: ompNoteTyped, plan: keepTypedPlan) == .unknown)
        let stopFromNotePlan = try DialogActionPlanner.plan(.dismiss, for: ompNoteOpen)
        #expect(BlockedCardStore.answerKind(.dismiss, on: ompNoteOpen, plan: stopFromNotePlan) == .decline)

        // 2. Generic dialog options: permission role, request match, fallback labels, and unknown.
        let genericRows = Self.genericClaudeRows(
            title: "Which database?",
            options: [
                "Yes, allow once",
                "Allow once",
                "Postgres (Recommended)",
                "No, skip",
                "Deny",
                "Don't allow",
                "Reject",
                "Inspect details",
            ])
        let expectations: [(Int, BlockedAnswerKind)] = [
            (1, .answer),
            (2, .answer),
            (3, .answer),
            (4, .decline),
            (5, .decline),
            (6, .decline),
            (7, .decline),
            (8, .unknown),
        ]
        let singleQuestion = ChatPendingRequest(
            entryID: ChatEntryID("q-db"), callID: "toolu_db", kind: .question, toolName: "AskUserQuestion",
            summary: "Which database?",
            questions: [ChatQuestion(text: "Which database?", options: ["Postgres", "SQLite"])])
        for (number, expected) in expectations {
            let pane = FakePane(ScreenFixture.synthetic(genericRows))
            await pane.react(to: [String(number)], with: try ScreenFixture.screen("claude-01-ready"))
            let recorded = RecordedAnswers()
            let store = Self.store(.claude, pane: pane) { kind in
                await recorded.append(kind)
            }
            store.update(transcript: Self.transcript(pending: [singleQuestion]))
            store.update(activity: .blocked)
            await store.refresh()
            guard case .generic = store.content else {
                Issue.record("Expected generic card for option \(number), got \(store.content)")
                return
            }

            await store.press(number: number)

            #expect(await pane.keys == [[String(number)]], "option \(number)")
            #expect(await recorded.kinds == [expected], "option \(number)")
        }

        // Without a matching single-question request, "Postgres (Recommended)" is unknown too.
        do {
            let pane = FakePane(ScreenFixture.synthetic(genericRows))
            await pane.react(to: ["3"], with: try ScreenFixture.screen("claude-01-ready"))
            let recorded = RecordedAnswers()
            let store = Self.store(.claude, pane: pane) { kind in
                await recorded.append(kind)
            }
            store.update(activity: .blocked)
            await store.refresh()
            await store.press(number: 3)
            #expect(await pane.keys == [["3"]])
            #expect(await recorded.kinds == [.unknown])
        }
    }

    private static func genericClaudeRows(title: String, options: [String]) -> [String] {
        var rows = [
            SGR.claudeRule(108),
            " \(SGR.reset)\(SGR.bold)\(title)\(SGR.reset)",
            "",
        ]
        for (offset, label) in options.enumerated() {
            let number = offset + 1
            if offset == 0 {
                rows.append(
                    " \(SGR.reset)\(SGR.claudeAccent)❯ \(SGR.reset)\(SGR.claudeInactive)\(number). \(SGR.reset)\(SGR.claudeAccent)\(label)\(SGR.reset)")
            } else {
                rows.append("   \(SGR.reset)\(SGR.claudeInactive)\(number). \(SGR.reset)\(label)")
            }
        }
        rows.append("")
        rows.append(" \(SGR.reset)\(SGR.claudeInactive)Esc to cancel · Enter to confirm\(SGR.reset)")
        return rows
    }

    /// A store showing agy-44's two questions as a form.
    private static func agyColorAndSeasonForm(on pane: FakePane) async throws -> BlockedCardStore {
        let store = Self.store(.agy, pane: pane)
        var ask = Self.agyCall("agy:9:tool:0", "ask_question", .question, "What is your favorite color?")
        ask.questions = [
            ChatQuestion(text: "What is your favorite color?", options: ["Red", "Blue"].map { .init(label: $0) }),
            ChatQuestion(text: "What is your favorite season?", options: ["Summer", "Winter"].map { .init(label: $0) }),
        ]
        store.update(transcript: Self.agyTranscript(open: [ask], status: .awaitingApproval))
        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let card) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return store
        }
        _ = try #require(QuestionForm(card: card))
        return store
    }

    /// agy's edit dialog captured in `stem`, a pane `width` cells wide,
    /// adding `line` where it added `date`: padded to the dialog's edge, or
    /// cut there as agy cuts a long line.
    private static func agyEdit(_ stem: String, width: Int, adding line: String) throws -> ANSIScreen {
        let text = try ScreenFixture.text(stem)
        // `  2  +  ` leads the row.
        let room = width - 8
        let date = "date" + String(repeating: " ", count: room - 4)
        try #require(text.contains(date))
        let shown = String(line.prefix(room))
        return ANSIScreenDecoder.decode(
            text.replacingOccurrences(of: date, with: shown + String(repeating: " ", count: room - shown.count)))
    }

    private static func agyCall(
        _ id: String, _ tool: String, _ kind: ChatToolActivity.Kind, _ summary: String
    ) -> ChatPendingRequest {
        ChatPendingRequest(entryID: ChatEntryID(id), callID: id, kind: kind, toolName: tool, summary: summary)
    }

    /// agy's calls in one open turn, every row with `status`, each offered
    /// to the card as the reducer offers open calls.
    private static func agyTranscript(open: [ChatPendingRequest], status: ChatToolActivity.Status) -> ChatTranscript {
        let entries = open.enumerated().map { index, request in
            ChatEntry(
                id: request.entryID, sourceOffset: UInt64(index),
                content: .tool(
                    ChatToolActivity(
                        kind: request.kind, name: request.toolName, title: request.summary, status: status,
                        callID: request.callID)))
        }
        return ChatTranscript(entries: entries, pendingRequests: open)
    }

    private static func question(_ id: String) -> ChatPendingRequest {
        ChatPendingRequest(
            entryID: ChatEntryID(id), callID: id, kind: .question, toolName: "AskUserQuestion", summary: "Colors")
    }

    private static func bash(_ id: String, _ command: String) -> ChatPendingRequest {
        ChatPendingRequest(
            entryID: ChatEntryID(id), callID: id, kind: .command, toolName: "Bash", summary: command)
    }

    /// A conversation whose newest turn failed, as OpenCode's `idle` row
    /// records a provider error.
    private static func failedTurn(_ message: String) -> ChatTranscript {
        let prompt = ChatEntryID("oc:msg_prompt")
        return ChatTranscript(
            entries: [
                ChatEntry(
                    id: prompt, sourceOffset: 1,
                    content: .user(ChatUserMessage(text: "Reply with exactly the word pong."))),
                ChatEntry(
                    id: ChatEntryID("oc:msg_idle"), sourceOffset: 2,
                    content: .notice(ChatNotice(kind: .error, title: message))),
            ],
            turns: [ChatTurn(firstEntryID: prompt, ending: .failed)])
    }

    /// Calls waiting for approval, running past it, and resolved.
    private static func transcript(
        pending: [ChatPendingRequest] = [], running: [ChatPendingRequest] = [], resolved: [ChatPendingRequest] = []
    ) -> ChatTranscript {
        let entries = (pending.map { ($0, ChatToolActivity.Status.awaitingApproval) }
            + running.map { ($0, ChatToolActivity.Status.running) }
            + resolved.map { ($0, ChatToolActivity.Status.succeeded) }).enumerated().map { index, item in
                ChatEntry(
                    id: item.0.entryID, sourceOffset: UInt64(index),
                    content: .tool(
                        ChatToolActivity(
                            kind: item.0.kind, name: item.0.toolName, title: item.0.summary, status: item.1,
                            callID: item.0.callID)))
            }
        return ChatTranscript(entries: entries, pendingRequests: pending)
    }

    @Test func aClaudeAutoBlockCountdownDoesNotBlockApprovalOrAmendWhileTicking() async throws {
        let command =
            "cd /Users/developer/worktree/Heeler/704 && make test-ci-diagnostic-controls 2>&1 | tail -6; echo "
            + "\"make status=$?\"; T=$(mktemp -d /private/tmp/claude-501/-Users-developer-Documents-Heeler/"
            + "89ec3b9a-6cd9-457b-813e-7916029e55da/scratchpad/gate.XXXX); rm -rf $T"
        let request = Self.bash("toolu_gate", command)
        let pane = FakePane(ClaudeDialogRows.quotedBashScreen(countdown: "1:16"))
        let ready = try ScreenFixture.screen("claude-29-c3-after-immediate")
        let changedMessage = BlockedCardStore.changedMessage
        let store = BlockedCardStore(
            program: .claude,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { await pane.send($0) },
                paste: { await pane.paste($0) },
                typeWhileShowing: { typing, stillShows in
                    // Simulate herdr-core / tmux / Rex re-reading the screen a
                    // second later when the countdown has ticked again.
                    guard try await stillShows(pane.read()) else {
                        throw HerdrCoreChatTyping.Refusal(message: changedMessage)
                    }
                    switch typing {
                    case .keys(let keys):
                        await pane.send(keys)
                    case .paste(let text), .text(let text):
                        await pane.paste(text)
                    }
                }),
            clock: ManualClock().clock)
        store.update(transcript: Self.transcript(pending: [request]))
        store.update(activity: .blocked)
        await store.refresh()

        guard case .card(let shown) = store.content else {
            Issue.record("Expected a card, got \(store.content)")
            return
        }
        #expect(shown.request?.callID == "toolu_gate")
        let initialGeneration = store.dialogGeneration
        store.isCollapsed = true

        // A watch tick updates the terminal's countdown without resetting the
        // card's identity or unfolding it.
        await pane.show(ClaudeDialogRows.quotedBashScreen(countdown: "1:15"))
        await store.refresh()
        #expect(store.dialogGeneration == initialGeneration)
        #expect(store.isCollapsed)
        store.isCollapsed = false

        // Another second passes before observeBeforeActing, and another before
        // typeWhileShowing sends the digit.
        await pane.show(ClaudeDialogRows.quotedBashScreen(countdown: "1:14"))
        await pane.react(to: ["1"], with: ready)
        await store.perform(.choose(ordinal: 1))

        #expect(await pane.keys == [["1"]])
        #expect(store.notice == nil)
        #expect(store.progress == .ready)
        #expect(store.history.calls["toolu_gate"] == .allowed)

        // Multi-step Decline with Note also succeeds while the countdown ticks
        // between every step.
        let notePane = FakePane(ClaudeDialogRows.quotedBashScreen(countdown: "1:12"))
        await notePane.react(to: ["down"], with: ClaudeDialogRows.quotedBashScreen(countdown: "1:11", focused: 2))
        await notePane.react(
            to: ["tab"],
            with: ClaudeDialogRows.quotedBashScreen(countdown: "1:10", focused: 2, feedbackOrdinal: 2))
        let note = "Use a temporary folder under /tmp"
        let noteStore = BlockedCardStore(
            program: .claude,
            io: BlockedScreenIO(
                readScreen: { try await notePane.read() },
                sendKeys: { keys in
                    await notePane.send(keys)
                    if keys == ["enter"] { await notePane.show(ready) }
                },
                paste: { text in
                    await notePane.paste(text)
                    await notePane.show(
                        ClaudeDialogRows.quotedBashScreen(
                            countdown: "1:09", focused: 2, feedbackOrdinal: 2, feedbackText: text))
                }),
            clock: ManualClock().clock)
        noteStore.update(transcript: Self.transcript(pending: [request]))
        noteStore.update(activity: .blocked)
        await noteStore.refresh()

        await noteStore.perform(.amend(ordinal: 2, note: note))

        #expect(await notePane.keys == [["down"], ["tab"], ["enter"]])
        #expect(await notePane.pastes == [note])
        #expect(noteStore.notice == nil)
        #expect(noteStore.progress == .ready)
    }

    @Test func supersededIdleGatedCallStopsReadingAndCleanIdleWatchBacksOff() async throws {
        let pane = FakePane(ScreenFixture.synthetic(["  > "]))
        let clock = ManualClock()
        let parkedClock = BlockedCardClock(
            now: clock.clock.now,
            sleep: clock.parkedSleep(for:))
        let store = BlockedCardStore(
            program: .agy,
            io: BlockedScreenIO(
                readScreen: { try await pane.read() },
                sendKeys: { await pane.send($0) },
                paste: { await pane.paste($0) }),
            clock: parkedClock)

        let staleEdit = Self.agyCall("agy:1:tool:0", "edit_file", .fileEdit, "Edit A.swift")
        let supersededTranscript = ChatTranscript(
            entries: [
                ChatEntry(
                    id: staleEdit.entryID, sourceOffset: 0,
                    content: .tool(
                        ChatToolActivity(
                            kind: .fileEdit, name: "edit_file", title: "Edit A.swift",
                            status: .awaitingApproval, callID: staleEdit.callID))),
                ChatEntry(
                    id: ChatEntryID("agy:2:user"), sourceOffset: 1,
                    content: .user(ChatUserMessage(text: "Move on to B.swift"))),
            ],
            pendingRequests: [staleEdit])
        store.update(transcript: supersededTranscript)
        store.update(activity: .idle)
        await store.refresh()
        #expect(await pane.reads == 0)

        // An open gated call in the latest turn watches and backs off 1s -> 2s -> 5s when clean.
        let currentEdit = Self.agyCall("agy:3:tool:0", "edit_file", .fileEdit, "Edit B.swift")
        store.update(transcript: Self.agyTranscript(open: [currentEdit], status: .awaitingApproval))
        store.show()
        defer { store.end() }

        await clock.untilParked(for: .seconds(1))
        #expect(await pane.reads == 1)

        clock.advance(.seconds(1))
        await clock.untilParked(for: .seconds(2))
        #expect(await pane.reads == 2)

        clock.advance(.seconds(2))
        await clock.untilParked(for: .seconds(5))
        #expect(await pane.reads == 3)
    }

    @Test func showingAnIdleAgyArmsOneReadAndFindsAnActiveDialog() async throws {
        let edit = FakePane(try ScreenFixture.screen("agy-47-perm-file-edit-default-120x40"))
        let clock = ManualClock()
        let store = BlockedCardStore(
            program: .agy,
            io: BlockedScreenIO(
                readScreen: { try await edit.read() },
                sendKeys: { await edit.send($0) },
                paste: { await edit.paste($0) }),
            clock: BlockedCardClock(now: clock.clock.now, sleep: clock.parkedSleep(for:)))
        defer { store.end() }

        store.update(activity: .idle)
        store.show()
        await clock.untilParked(for: .seconds(1))

        #expect(await edit.reads == 1)
        guard case .card(let card) = store.content else {
            Issue.record("Expected show() on idle agy to read the active edit dialog, got \(store.content)")
            return
        }
        #expect(card.dialog.kind == .agyFileEdit)
    }

    @Test func cmuxAgyWorkspaceTrustAndUnmatchedPromptsPresentAndAnswerWithLiveRecheck() async throws {
        let holder = CmuxChatHolder(
            surfaceID: "pane", connectionID: UUID(), pid: 77, program: .agy, start: "birth")
        let liveStamp = CmuxDialogRead(holder: holder, showsLiveRows: true, localWrites: 0)

        // 1. Pre-session workspace trust (no session check, 0 pending requests).
        var trustScreen = try ScreenFixture.screen("agy-00-trust-prompt-191x49")
        trustScreen.cmuxDialogRead = liveStamp
        let trustPane = FakePane(trustScreen)
        await trustPane.react(to: ["enter"], with: try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        let trustStore = Self.store(.agy, pane: trustPane)
        trustStore.readRexRequests = { [] }
        trustStore.update(awaitingSession: true)
        await trustStore.refresh()

        guard case .card(let trustCard) = trustStore.content else {
            Issue.record("Expected cmux agy workspace trust card, got \(trustStore.content)")
            return
        }
        #expect(trustCard.dialog.kind == .agyWorkspaceTrust)
        await trustStore.perform(.choose(ordinal: 1), shownCard: trustCard)
        #expect(await trustPane.keys == [["enter"]])
        #expect(trustStore.content == .none)

        // 2. Ambiguous parallel pending requests (>1 matches) still present and answer with live recheck.
        var cmdScreen = try ScreenFixture.screen("agy-30-perm-run-command-default-120x40")
        cmdScreen.cmuxDialogRead = liveStamp
        let cmdPane = FakePane(cmdScreen)
        await cmdPane.react(to: ["1"], with: try ScreenFixture.screen("agy-02-idle-empty-120x40"))
        let first = Self.agyCall("agy:1:tool:0", "run_command", .command, "sleep 40; echo probe-done")
        let second = Self.agyCall("agy:1:tool:1", "run_command", .command, "sleep 40; echo probe-done")
        let cmdStore = Self.store(.agy, pane: cmdPane)
        cmdStore.captureSessionCheck = { ("session", { true }) }
        cmdStore.readRexRequests = { [first, second] }
        cmdStore.update(transcript: Self.agyTranscript(open: [first, second], status: .awaitingApproval))
        cmdStore.update(activity: .blocked)
        await cmdStore.refresh()

        guard case .card(let cmdCard) = cmdStore.content else {
            Issue.record("Expected cmux agy command card even with ambiguous parallel calls, got \(cmdStore.content)")
            return
        }
        #expect(cmdCard.dialog.kind == .agyCommand)
        #expect(cmdCard.request == nil)
        await cmdStore.perform(.choose(ordinal: 1), shownCard: cmdCard)
        #expect(await cmdPane.keys == [["1"]])
        #expect(cmdStore.content == .none)

        // 3. Stale viewport (showsLiveRows == false) stays unreadable and sends nothing.
        var staleScreen = try ScreenFixture.screen("agy-30-perm-run-command-default-120x40")
        staleScreen.cmuxDialogRead = CmuxDialogRead(holder: holder, showsLiveRows: false, localWrites: 0)
        let stalePane = FakePane(staleScreen)
        let staleStore = Self.store(.agy, pane: stalePane)
        staleStore.captureSessionCheck = { ("session", { true }) }
        staleStore.readRexRequests = { [] }
        staleStore.update(activity: .blocked)
        await staleStore.refresh()
        #expect(staleStore.content == .unreadable)
        #expect(await stalePane.keys.isEmpty)
    }

    @Test func checksCmuxClaudeBacksOffWhenIdleWithClearScreenAndWakesOnBlocked() async throws {
        let chat = try ScriptChat("claude-01-ready")
        let store = chat.store
        defer { store.end() }
        store.update(transcript: Self.transcript(), recordEnd: 41)
        store.readRexRequests = { [] }
        store.update(activity: .idle)

        store.show()
        // First clear idle read backs off to 5s instead of waking every 1s.
        try #require(await chat.clock.parks(for: .seconds(5)))
        #expect(await chat.pane.reads == 1)

        // Second clear idle read settles to 15s.
        try #require(await chat.clock.pass(.seconds(5)))
        try #require(await chat.clock.parks(for: .seconds(15)))
        #expect(await chat.pane.reads == 2)

        // Becoming blocked cancels the calm idle sleep immediately and returns to 1s sampling.
        await chat.pane.show(try ScriptChat.screen("claude-39-c8-phone-question-titled-rule", stamp: chat.stamp))
        chat.clock.advance(.seconds(1))
        store.update(activity: .blocked)
        try #require(await chat.clock.parks(for: .seconds(1)))
        #expect(await chat.pane.reads == 3)

        try await chat.tick()
        guard case .card = store.content else {
            Issue.record("Expected immediate wake and dialog confirmation when blocked, got \(store.content)")
            return
        }
    }

    @Test func autoAcceptsWorkspaceTrustForKevinLaunchedFolderOnly() async throws {
        let holder = CmuxChatHolder(
            surfaceID: "pane", connectionID: UUID(), pid: 88, program: .agy, start: "birth")
        let liveStamp = CmuxDialogRead(holder: holder, showsLiveRows: true, localWrites: 0)
        var trustScreen = ScreenFixture.synthetic([
            "Accessing workspace:",
            "",
            "/Users/samuelreed/git/oss",
            "",
            "Do you trust the contents of this project?",
            "",
            "Antigravity CLI requires permission to read, edit, and execute files here.",
            "",
            "> Yes, I trust this folder",
            "  No, exit",
            "",
            "  ↑/↓ Navigate · enter Confirm",
        ])
        trustScreen.cmuxDialogRead = liveStamp
        let readyScreen = try ScreenFixture.screen("agy-02-idle-empty-120x40")

        // 1. Matching folder launched by Kevin auto-clicks through and notifies once.
        let matchingPane = FakePane(trustScreen)
        await matchingPane.react(to: ["enter"], with: readyScreen)
        var autoTrustedCount = 0
        let store = BlockedCardStore(
            program: .agy,
            io: BlockedScreenIO(
                readScreen: { try await matchingPane.read() },
                sendKeys: { await matchingPane.send($0) },
                paste: { await matchingPane.paste($0) },
                autoTrustDirectory: { "/Users/samuelreed/git/oss/" },
                onAutoTrusted: { autoTrustedCount += 1 }),
            clock: ManualClock().clock)
        store.readRexRequests = { [] }
        store.update(awaitingSession: true)
        await store.refresh()
        await store.waitForAutoTrustForTesting()

        #expect(await matchingPane.keys == [["enter"]])
        #expect(store.content == .none)
        #expect(autoTrustedCount == 1)

        // 2. Mismatched folder stays manual and sends no keys.
        let mismatchPane = FakePane(trustScreen)
        let mismatchStore = BlockedCardStore(
            program: .agy,
            io: BlockedScreenIO(
                readScreen: { try await mismatchPane.read() },
                sendKeys: { await mismatchPane.send($0) },
                paste: { await mismatchPane.paste($0) },
                autoTrustDirectory: { "/Users/samuelreed/git/other" }),
            clock: ManualClock().clock)
        mismatchStore.readRexRequests = { [] }
        mismatchStore.update(awaitingSession: true)
        await mismatchStore.refresh()
        await mismatchStore.waitForAutoTrustForTesting()

        #expect(await mismatchPane.keys.isEmpty)
        guard case .card(let shown) = mismatchStore.content else {
            Issue.record("Expected mismatched folder trust prompt to remain manual, got \(mismatchStore.content)")
            return
        }
        #expect(shown.dialog.kind == .agyWorkspaceTrust)

        // 3. Unlaunched pane (nil autoTrustDirectory) stays manual and sends no keys.
        let manualPane = FakePane(trustScreen)
        let manualStore = Self.store(.agy, pane: manualPane)
        manualStore.readRexRequests = { [] }
        manualStore.update(awaitingSession: true)
        await manualStore.refresh()
        await manualStore.waitForAutoTrustForTesting()

        #expect(await manualPane.keys.isEmpty)
        if case .card(let manualCard) = manualStore.content {
            #expect(manualCard.dialog.kind == .agyWorkspaceTrust)
        } else {
            Issue.record("Expected unlaunched trust prompt to remain manual, got \(manualStore.content)")
        }
    }

    @Test func workspaceTrustPathMatchingHandlesTildeAndTrailingSlash() {
        #expect(BlockedCardStore.workspaceTrustMatches(dialogPath: "/Users/sam/git/oss", expectedDirectory: "/Users/sam/git/oss"))
        #expect(BlockedCardStore.workspaceTrustMatches(dialogPath: "/Users/sam/git/oss", expectedDirectory: "/Users/sam/git/oss/"))
        #expect(BlockedCardStore.workspaceTrustMatches(dialogPath: "/Users/sam/git/oss", expectedDirectory: "~/git/oss"))
        #expect(BlockedCardStore.workspaceTrustMatches(dialogPath: "~/git/oss", expectedDirectory: "/Users/sam/git/oss"))
        #expect(BlockedCardStore.workspaceTrustMatches(dialogPath: "/private/tmp/proj", expectedDirectory: "/tmp/proj"))
        #expect(!BlockedCardStore.workspaceTrustMatches(dialogPath: "/Users/sam/git/kevin", expectedDirectory: "/Users/sam/git/oss"))
        #expect(!BlockedCardStore.workspaceTrustMatches(dialogPath: "/Users/sam/other/oss", expectedDirectory: "~/oss"))
    }
}

@MainActor
private final class StoreBox {
    weak var store: BlockedCardStore?
}

private actor RecordedAnswers {
    private(set) var kinds: [BlockedAnswerKind] = []

    func append(_ kind: BlockedAnswerKind) {
        kinds.append(kind)
    }
}

/// The Agent's pane: one screen at a time, which keys can replace.
private actor FakePane {
    private var screen: ANSIScreen
    private var reactions: [[String]: ANSIScreen] = [:]
    private var queuedReactions: [[String]: [ANSIScreen]] = [:]
    private var pasteReactions: [String: ANSIScreen] = [:]
    private(set) var keys: [[String]] = []
    private(set) var pastes: [String] = []
    private(set) var reads = 0
    private var failsReads = false
    private var readsLeftToFail = 0

    init(_ screen: ANSIScreen) {
        self.screen = screen
    }

    func read() throws -> ANSIScreen {
        reads += 1
        if failsReads { throw TransportError.channelFailed(detail: "timed out") }
        if readsLeftToFail > 0 {
            readsLeftToFail -= 1
            throw TransportError.channelFailed(detail: "timed out")
        }
        return screen
    }

    /// The next `count` reads throw, as a core's first paint that missed its
    /// timeout does.
    func failNextReads(_ count: Int) {
        readsLeftToFail = count
    }

    /// Every read throws, as a timed-out `agent.read` does, until called
    /// with false.
    func failReads(_ fails: Bool) {
        failsReads = fails
    }

    func show(_ screen: ANSIScreen) {
        self.screen = screen
    }

    func react(to keys: [String], with screen: ANSIScreen) {
        reactions[keys] = screen
    }

    /// One screen per press of `keys`, in turn, before any fixed reaction.
    func react(to keys: [String], withEach screens: [ANSIScreen]) {
        queuedReactions[keys] = screens
    }

    func send(_ keys: [String]) {
        self.keys.append(keys)
        if var queue = queuedReactions[keys], !queue.isEmpty {
            screen = queue.removeFirst()
            queuedReactions[keys] = queue
        } else if let next = reactions[keys] {
            screen = next
        }
    }

    func react(toPaste text: String, with screen: ANSIScreen) {
        pasteReactions[text] = screen
    }

    func paste(_ text: String) {
        pastes.append(text)
        if let next = pasteReactions[text] { screen = next }
    }
}

@Suite("Agent quick key names")
struct AgentQuickKeyHerdrNameTests {
    @Test func everyKeyThePadSendsIsOneHerdrAccepts() {
        let pad: [AgentQuickKey] = [.escape, .tab, .backspace, .left, .up, .right, .shiftTab, .down, .enter]
        for key in pad {
            let name = key.herdrKeyName
            #expect(name.map(HerdrKeyGrammar.accepts) == true, "\(key) as \(String(describing: name))")
        }
        #expect(AgentQuickKey.character("+").herdrKeyName == "plus")
        #expect(AgentQuickKey.character(" ").herdrKeyName == "space")
        #expect(AgentQuickKey.function(.f5).herdrKeyName == "f5")
    }

    @Test func keysHerdrHasNoNameForStayUnsent() {
        for key: AgentQuickKey in [.home, .end, .insert, .forwardDelete, .pageUp, .pageDown, .character("👍🏽")] {
            #expect(key.herdrKeyName == nil)
        }
    }
}

@Suite("Blocked request match")
struct BlockedRequestMatchTests {
    private func dialog(_ stem: String) throws -> BlockedDialog {
        let result = BlockedDialogParser.parse(try ScreenFixture.screen(stem), program: ScreenFixture.program(stem))
        return try #require(result.dialog, "\(stem) parsed as \(result)")
    }

    private func request(
        _ id: String, _ tool: String, _ summary: String, kind: ChatToolActivity.Kind = .command,
        questions: [ChatQuestion] = []
    ) -> ChatPendingRequest {
        ChatPendingRequest(
            entryID: ChatEntryID(id), callID: id, kind: kind, toolName: tool, summary: summary, questions: questions)
    }

    @Test func aBashDialogMatchesItsCommandEvenWrappedNarrow() throws {
        let requests = [
            request("a", "Bash", "touch other.txt"), request("b", "Bash", "touch n1.txt"),
            request("c", "Bash", "touch n1.txt"),
        ]
        // Two identical calls: the older one asked first.
        #expect(BlockedRequestMatch.request(for: try dialog("claude-27-n1-narrow-bash"), in: requests)?.callID == "b")
    }

    @Test func aQuestionCutToAPhonesHeightReadsWholeFromItsCall() throws {
        let dialog = try #require(
            ClaudeDialogParser.parse(ScreenFixture.cmuxQuestion("huge").chatScreen).dialog)
        let part = try #require(dialog.subject.question).dropLast()
        let asked = ChatQuestion(
            text: "First, the plan. \(part)even checks. Go on?", options: ["Upload build 45", "Hold"])
        func match(_ questions: [ChatQuestion]) -> ChatPendingRequest? {
            let call = request("a", "AskUserQuestion", asked.text, kind: .question, questions: questions)
            return BlockedRequestMatch.request(for: dialog, in: [call])
        }

        let call = try #require(match([asked]))
        #expect(BlockedCard(dialog: dialog, request: call).fullQuestion == asked)
        #expect(match([asked, asked]) == nil)
        #expect(match([ChatQuestion(text: asked.text, options: ["Upload build 46", "Hold"])]) == nil)
        #expect(match([ChatQuestion(text: "Ship it?", options: asked.options)]) == nil)
    }

    @Test func aCutOffCommandMatchesTheCallItStarts() throws {
        let requests = [request("a", "Bash", "touch c1.txt && echo done")]
        #expect(BlockedRequestMatch.request(for: try dialog("claude-02-c1-bash-blocked"), in: requests)?.callID == "a")
        #expect(BlockedRequestMatch.request(for: try dialog("claude-02-c1-bash-blocked"), in: [request("b", "Bash", "touch")]) == nil)
    }

    @Test func filesMatchByNameAndFetchesByURL() throws {
        let edit = request("e", "Edit", "/work/probe/q.txt", kind: .fileEdit)
        #expect(BlockedRequestMatch.request(for: try dialog("claude-22-c7-edit"), in: [edit])?.callID == "e")
        #expect(
            BlockedRequestMatch.request(
                for: try dialog("claude-22-c7-edit"), in: [request("w", "Edit", "/work/q.md", kind: .fileEdit)]) == nil)
        let fetch = request("f", "WebFetch", "https://example.com/", kind: .web)
        #expect(BlockedRequestMatch.request(for: try dialog("claude-24-c8-webfetch"), in: [fetch])?.callID == "f")
        // The call names the bare host; the dialog shows `https://example.com/`.
        let bare = request("b", "WebFetch", "https://example.com", kind: .web)
        #expect(BlockedRequestMatch.request(for: try dialog("claude-24-c8-webfetch"), in: [bare])?.callID == "b")
        let other = request("o", "WebFetch", "https://example.org", kind: .web)
        #expect(BlockedRequestMatch.request(for: try dialog("claude-24-c8-webfetch"), in: [other]) == nil)
        // Hosts that only start with the shown host are other hosts.
        for url in ["https://example.com.au", "https://example.community/x", "https://example.com:8080"] {
            let longer = request("l", "WebFetch", url, kind: .web)
            #expect(BlockedRequestMatch.request(for: try dialog("claude-24-c8-webfetch"), in: [longer]) == nil)
        }
        // A path on the same host still matches, as before.
        let path = request("p", "WebFetch", "https://example.com/docs?q=1", kind: .web)
        #expect(BlockedRequestMatch.request(for: try dialog("claude-24-c8-webfetch"), in: [path])?.callID == "p")
    }

    @Test func aReadMatchesItsFile() throws {
        let path = "/var/folders/zz/probe0placeholder00000000000gn/T/heeler.hnDAu48H/"
            + "stage-474a20ea-59f3-48eb-8639-56c1977b6d41/image.jpg"
        let read = request("r", "Read", path, kind: .fileRead)
        let shown = try dialog("claude-43-c12-read-file")
        let edit = request("e", "Edit", path, kind: .fileEdit)
        #expect(BlockedRequestMatch.request(for: shown, in: [edit, read])?.callID == "r")
        // Staged images all share a name: an older Read of another one is not it.
        let other = request(
            "o", "Read",
            "/var/folders/zz/probe0placeholder00000000000gn/T/heeler.hnDAu48H/"
                + "stage-0b1c2d3e-0000-4000-8000-000000000000/image.jpg",
            kind: .fileRead)
        #expect(BlockedRequestMatch.request(for: shown, in: [other, read])?.callID == "r")
        #expect(BlockedRequestMatch.request(for: shown, in: [other]) == nil)
    }

    @Test func questionsMatchByTheirText() throws {
        let colors = request(
            "q", "AskUserQuestion", "Which colors?\nWhich size?", kind: .question,
            questions: [ChatQuestion(text: "Which colors?"), ChatQuestion(text: "Which size?")])
        #expect(BlockedRequestMatch.request(for: try dialog("claude-08-c4-auq-q1"), in: [colors])?.callID == "q")
        let codex = request(
            "c", "request_user_input", "Pick a color", kind: .question, questions: [ChatQuestion(text: "Pick a color")])
        #expect(BlockedRequestMatch.request(for: try dialog("codex-04-x3-q1"), in: [codex])?.callID == "c")
    }

    @Test func aPlanCardShowsTheCallsPlanOnlyWhenTheScreenAgrees() throws {
        // Claude Code 2.1.301, phone width: Write to the plan file and
        // ExitPlanMode in one message; the call holds the previous plan.
        let dialog = try dialog("claude-38-c8-phone-plan-stale-call")
        #expect(dialog.kind == .claudePlan)
        let shown = dialog.body.filter { !$0.hasPrefix("Claude has written up a plan") }
        let plan = { (name: String) in
            "# Plan: create \(name)\n\n## Context\nThe user wants a file `\(name)` in "
                + "`/private/tmp/heeler-iso-4h/proj-claude-b` containing the single word `probe`.\n\n## Steps\n"
                + "1. Use the Write tool to create `/private/tmp/heeler-iso-4h/proj-claude-b/\(name)` with the "
                + "content `probe`.\n2. Verify with the Read tool that the file contains exactly `probe`.\n\n"
                + "## Verification\nRead `\(name)` and confirm it holds only the word `probe`.\n"
        }
        #expect(BlockedRequestMatch.claudePlanText(call: plan("q.txt"), shownRows: shown) == plan("q.txt"))
        let stale = BlockedRequestMatch.claudePlanText(call: plan("p2.txt"), shownRows: shown)
        #expect(stale == shown.joined(separator: "\n"))
        #expect(stale.contains("Plan: create q.txt"))
        #expect(BlockedRequestMatch.claudePlanText(call: nil, shownRows: shown) == stale)
    }

    @Test func aPlanWithAWrappedTableAndARenumberedListStillAgrees() {
        let call = "# Plan\n\n| Step | Command |\n| --- | --- |\n| Create the file named | touch a.txt && echo done |\n\n"
            + "1. First thing to do here\n1. Second thing to do here\n"
        // Drawn the way the terminal draws them: cells wrapped side by
        // side, the list renumbered.
        let shown = [
            "Plan", "┌────────────┬──────────────┐", "│ Step       │ Command      │",
            "├────────────┼──────────────┤", "│ Create the │ touch a.txt  │", "│ file named │ && echo done │",
            "└────────────┴──────────────┘", "1. First thing to do here", "2. Second thing to do here",
        ]
        #expect(BlockedRequestMatch.claudePlanText(call: call, shownRows: shown) == call)
        let other = call.replacingOccurrences(of: "touch a.txt", with: "touch b.txt")
        #expect(BlockedRequestMatch.claudePlanText(call: other, shownRows: shown) == shown.joined(separator: "\n"))
    }

    @Test func anOMPApprovalMatchesItsToolAndCommand() throws {
        let approval = try dialog("omp-24-approval-a-dialog")
        let requests = [
            request("a", "bash", "echo approved-1"), request("b", "read", "echo approved-2", kind: .fileRead),
            request("c|fc", "bash", "echo approved-2 && echo more"),
        ]
        #expect(BlockedRequestMatch.request(for: approval, in: requests)?.callID == "c|fc")
        #expect(BlockedRequestMatch.request(for: approval, in: [request("d", "Bash", "echo approved-2")]) == nil)
    }

    /// A command by its start, a file by its name, a question by its text.
    /// The subagent panel and the fork question have no call, and a
    /// subagent's approval names neither a command nor a file, so they
    /// match none of these.
    @Test(arguments: [
        "grok-12-permission-command", "grok-13-permission-compound", "grok-14-permission-edit", "grok-15-question",
        "grok-16-subagent-panel", "grok-35-permission-subagent-62", "grok-36-permission-command-40",
        "grok-37-permission-command-62", "grok-38-fork-question-62",
    ])
    func grokCardsMatchTheirCall(stem: String) throws {
        let question = "How should we handle the README rename plan?"
        let requests = [
            request("compound", "run_terminal_command", #"chmod 600 README.md; echo "EXIT_CODE:$?"; ls -l README.md"#),
            request("command", "run_terminal_command", "chmod 644 README.md"),
            request("write", "write", "/Users/developer/scratch/cap-grok-a/proj/notes.txt", kind: .fileWrite),
            request(
                "ask", "ask_user_question", question, kind: .question, questions: [ChatQuestion(text: question)]),
            // The same command under another tool's name never matches.
            request("read", "read_file", "chmod 644 README.md", kind: .fileRead),
        ]
        let expected = [
            "grok-12-permission-command": "command", "grok-13-permission-compound": "compound",
            "grok-14-permission-edit": "write", "grok-15-question": "ask", "grok-36-permission-command-40": "command",
            "grok-37-permission-command-62": "command",
        ]

        #expect(BlockedRequestMatch.request(for: try dialog(stem), in: requests)?.callID == expected[stem])
        #expect(BlockedRequestMatch.request(for: try dialog(stem), in: [requests[4]]) == nil)
    }

    /// OpenCode's action names the call's kind, and its target is the
    /// call's file; a question matches the call asking it.
    @Test func openCodeDialogsMatchTheirCallsByKindAndTarget() throws {
        let permission = try dialog("opencode-10-permission-180")
        let requests = [
            request("a", "bash", "cat .env"), request("b", "read", "/w/project/.env.example", kind: .fileRead),
            request("c", "read", "/w/project/.env", kind: .fileRead),
        ]
        #expect(BlockedRequestMatch.request(for: permission, in: requests)?.callID == "c")
        let write = request("d", "write", "/w/project/.env", kind: .fileWrite)
        #expect(BlockedRequestMatch.request(for: permission, in: [write]) == nil)

        let wrapped = try dialog("opencode-37-permission-long-62")
        let path = "config/scratch-environments/placeholder-staging-environment/phone-width-capture/dummy-settings.env"
        let read = request("e", "read", "/w/project/" + path, kind: .fileRead)
        #expect(BlockedRequestMatch.request(for: wrapped, in: [read])?.callID == "e")

        let question = try dialog("opencode-13-question-180")
        let asked = request("q", "question", "Do you prefer red or blue?", kind: .question)
        #expect(BlockedRequestMatch.request(for: question, in: [request("x", "bash", "ls"), asked])?.callID == "q")
        let other = request("y", "question", "Which size?", kind: .question)
        #expect(BlockedRequestMatch.request(for: question, in: [other]) == nil)
    }

    @Test func aCodexCommandMatchesInsideItsScript() throws {
        let script = request("x", "exec", "await tools.exec_command({cmd: \"touch x1.txt\"})")
        #expect(BlockedRequestMatch.request(for: try dialog("codex-01-x1-exec"), in: [script])?.callID == "x")
        #expect(BlockedRequestMatch.request(for: try dialog("codex-01-x1-exec"), in: [request("y", "exec", "ls")]) == nil)
    }

    /// A whole command or path matches only the call with that command or
    /// path; one the screen cut matches the call it starts.
    @Test func agyCommandsAndFilesMatchWholeOrByTheirCutStart() throws {
        let command = try dialog("agy-30-perm-run-command-default-120x40")
        let narrow = try dialog("agy-31-perm-run-command-default-40x30")
        let longer = request("l", "run_command", "sleep 40; echo probe-done; rm -rf build")
        let run = request("r", "run_command", "sleep 40; echo probe-done")
        for shown in [command, narrow] {
            #expect(!shown.subject.isRequestCut)
            #expect(BlockedRequestMatch.request(for: shown, in: [request("o", "run_command", "ls"), longer, run])?.callID == "r")
            #expect(BlockedRequestMatch.request(for: shown, in: [longer]) == nil)
        }
        #expect(BlockedRequestMatch.request(for: command, in: [request("v", "view_file", "sleep 40; echo probe-done")]) == nil)
        let cut = try agyDialog(
            "agy-30-perm-run-command-default-120x40", replacing: "   sleep 40; echo probe-done", with: "   sleep 40; echo pro…")
        #expect(cut.subject.isRequestCut)
        #expect(cut.subject.command == "sleep 40; echo pro")
        #expect(BlockedRequestMatch.request(for: cut, in: [request("o", "run_command", "ls"), run])?.callID == "r")

        let path = "/Users/developer/projects/fruits/fruits.txt"
        let edit = try dialog("agy-47-perm-file-edit-default-120x40")
        #expect(!edit.subject.isRequestCut && !edit.subject.changesAreCut)
        // A write over a file asks as an edit.
        for tool in ["replace_file_content", "edit_file", "write_to_file"] {
            #expect(BlockedRequestMatch.request(for: edit, in: [request("e", tool, path, kind: .fileEdit)])?.callID == "e")
        }
        let other = request("x", "replace_file_content", "/Users/developer/projects/fruits/calc.py", kind: .fileEdit)
        #expect(BlockedRequestMatch.request(for: edit, in: [other]) == nil)
        let backup = request("b", "edit_file", path + ".bak", kind: .fileEdit)
        #expect(BlockedRequestMatch.request(for: edit, in: [backup]) == nil)

        // At 40 columns agy cuts the path at the screen's edge.
        let created = "/Users/developer/projects/fruits2/a3note.txt"
        let create = try dialog("agy-99-perm-file-create-default-40x30")
        #expect(create.subject.isRequestCut && !create.subject.changesAreCut)
        #expect(BlockedRequestMatch.request(for: create, in: [request("w", "write_to_file", created, kind: .fileWrite)])?.callID == "w")
        #expect(BlockedRequestMatch.request(for: create, in: [request("e", "replace_file_content", created, kind: .fileEdit)]) == nil)
        #expect(!(try dialog("agy-99-perm-file-create-default-120x40")).subject.isRequestCut)
    }

    /// The card shows the screen's command, path and changed lines, and
    /// takes from the call only what the screen cut: another call's
    /// command or diff never stands in for what the screen shows whole.
    @Test func anAgyCardShowsTheScreenAndFillsInOnlyWhatItCut() throws {
        let command = try dialog("agy-30-perm-run-command-default-120x40")
        let other = request("t", "run_command", "sleep 40; echo probe-done; rm -rf build/tmp")
        #expect(BlockedRequestMatch.agyRequest(on: command, call: other) == "sleep 40; echo probe-done")
        let cut = try agyDialog(
            "agy-30-perm-run-command-default-120x40", replacing: "   sleep 40; echo probe-done", with: "   sleep 40; echo pro…")
        #expect(BlockedRequestMatch.agyRequest(on: cut, call: other) == "sleep 40; echo probe-done; rm -rf build/tmp")
        #expect(BlockedRequestMatch.agyRequest(on: cut, call: nil) == "sleep 40; echo pro…")

        let created = "/Users/developer/projects/fruits2/a3note.txt"
        let write = request("w", "write_to_file", created, kind: .fileWrite)
        #expect(BlockedRequestMatch.agyRequest(on: try dialog("agy-99-perm-file-create-default-40x30"), call: write) == created)

        // agy's dialog for approvals.jsonl step 24, with that call: the
        // screen's rows, not the call's line diff.
        let edit = try dialog("agy-47-perm-file-edit-default-120x40")
        let call = try Self.agyEditCall()
        #expect(BlockedRequestMatch.agyChanges(on: edit, call: call) == ["1  -  cherry", "1  +  cherry", "2  +  date"])
        #expect(BlockedRequestMatch.agyRequest(on: edit, call: call) == "/Users/developer/projects/fruits/fruits.txt")

        // A changed line cut at the edge: the call's change stands in.
        let long = try agyDialog(
            "agy-47-perm-file-edit-default-120x40", replacing: "date" + String(repeating: " ", count: 108),
            with: "date " + String(repeating: "x", count: 107))
        #expect(long.subject.changesAreCut)
        #expect(BlockedRequestMatch.agyChanges(on: long, call: call) == ["1     cherry", "2  +  date"])
        #expect(BlockedRequestMatch.agyChanges(on: long, call: nil) == Array(long.body.dropFirst()))
    }

    /// A permission read again at another width, its path or a changed
    /// line cut at the new edge, can be the same dialog; the next call's,
    /// which differs in a row both reads show, can't.
    @Test func agyReadsOfOneDialogAgreeWhereTheScreenCutThem() throws {
        let edit = try dialog("agy-47-perm-file-edit-default-120x40")
        for stem in [
            "agy-48-perm-file-edit-default-40x30", "agy-48-perm-file-edit-default-62x20",
            "agy-48-perm-file-edit-default-62x41",
        ] {
            #expect(BlockedRequestMatch.agyMayShowOneDialog(edit, try dialog(stem)))
        }
        let line = "date and a line long enough to be cut at forty columns"
        let wide = try agyDialog(
            "agy-47-perm-file-edit-default-120x40", replacing: "date" + String(repeating: " ", count: 108),
            with: line.padding(toLength: 112, withPad: " ", startingAt: 0))
        let narrow = try agyDialog(
            "agy-48-perm-file-edit-default-40x30", replacing: "date" + String(repeating: " ", count: 28),
            with: String(line.prefix(32)))
        #expect(!wide.subject.changesAreCut && narrow.subject.changesAreCut)
        #expect(wide.fingerprint != narrow.fingerprint)
        #expect(BlockedRequestMatch.agyMayShowOneDialog(wide, narrow))
        #expect(BlockedRequestMatch.agyMayShowOneDialog(narrow, wide))
        #expect(BlockedRequestMatch.agyRead(wide, showsAsMuchAs: narrow))
        #expect(!BlockedRequestMatch.agyRead(narrow, showsAsMuchAs: wide))
        // The next edit of the file adds another line, and a whole line
        // that only starts the same is another.
        let fig = try agyDialog(
            "agy-48-perm-file-edit-default-40x30", replacing: "date" + String(repeating: " ", count: 28),
            with: String("fig and a line long enough to be cut at forty columns".prefix(32)))
        #expect(!BlockedRequestMatch.agyMayShowOneDialog(wide, fig))
        #expect(!BlockedRequestMatch.agyMayShowOneDialog(edit, wide))
        #expect(!BlockedRequestMatch.agyMayShowOneDialog(edit, try dialog("agy-99-perm-file-create-default-120x40")))

        let command = try dialog("agy-30-perm-run-command-default-120x40")
        #expect(BlockedRequestMatch.agyMayShowOneDialog(command, try dialog("agy-31-perm-run-command-default-40x30")))
        let cut = try agyDialog(
            "agy-30-perm-run-command-default-120x40", replacing: "   sleep 40; echo probe-done", with: "   sleep 40; echo pro…")
        #expect(BlockedRequestMatch.agyMayShowOneDialog(command, cut))
        let other = try agyDialog(
            "agy-30-perm-run-command-default-120x40", replacing: "   sleep 40; echo probe-done",
            with: "   sleep 40; echo probe-fail")
        #expect(!BlockedRequestMatch.agyMayShowOneDialog(command, other))
    }

    /// Only a row a read cut agrees by its start: a changed line both
    /// reads show whole tells the next call's dialog apart, even while
    /// another line of each is cut at the edge (agy-141, 92 columns).
    @Test func agyRowsAgreeByTheirStartOnlyWhereTheScreenCutThem() throws {
        let long = "  2  +  " + String(repeating: "x", count: 84)
        func edit(setting first: String) throws -> BlockedDialog {
            try agyDialog(
                "agy-141-nocolor-perm-file-edit-92x47",
                replacing: [("  1     one", "  1  +  \(first)"), ("  2  +  two", long)])
        }
        let one = try edit(setting: "timeout = 1")
        let ten = try edit(setting: "timeout = 10")

        #expect(one.subject.cutChanges == [1])
        #expect(ten.subject.cutChanges == [1])
        #expect(!BlockedRequestMatch.agyMayShowOneDialog(one, ten))
        #expect(!BlockedRequestMatch.agyMayShowOneDialog(ten, one))
    }

    /// The call's change in the dialog's row format, from the real
    /// pending call: a line diff of its target and replacement, which keeps
    /// `cherry` as context where agy draws it removed and added again.
    @Test func agyChangeRowsAreTheCallsLineDiff() throws {
        let call = try Self.agyEditCall()
        let changes = try #require(call.fileChanges)
        #expect(BlockedRequestMatch.agyChangeRows(changes) == ["1     cherry", "2  +  date"])
        let shown = try dialog("agy-47-perm-file-edit-default-120x40")
        #expect(BlockedRequestMatch.agyChangeRows(changes) != Array(shown.body.dropFirst()))

        let write = ChatFileChanges(files: [
            .allAdded(path: "/Users/developer/projects/fruits2/a3note.txt", content: "hello a3\n", kind: .written)
        ])
        let create = try dialog("agy-99-perm-file-create-default-120x40")
        #expect(BlockedRequestMatch.agyChangeRows(write) == Array(create.body.dropFirst()))

        let context = ChatFileChanges(files: [
            ChatFileChange(
                path: "a.txt", kind: .updated,
                recorded: [ChatDiffHunk(oldStart: 4, oldLines: 2, newStart: 4, newLines: 2, lines: [" keep", "-old", "+new"])])
        ])
        #expect(BlockedRequestMatch.agyChangeRows(context) == ["4     keep", "5  -  old", "5  +  new"])
    }

    /// approvals.jsonl's edit_file call at step 24 while it waits on its
    /// dialog (agy-47): `cherry` becomes `cherry` and `date`.
    fileprivate static func agyEditCall() throws -> ChatPendingRequest {
        let transcript = try AgyTranscriptReducerTests.fixture("approvals.jsonl", steps: 21...24)
        return try #require(transcript.pendingRequests.first { $0.callID == "agy:24:tool:0" })
    }

    /// A capture with `old` replaced by `new`, which must occur in it.
    private func agyDialog(_ stem: String, replacing old: String, with new: String) throws -> BlockedDialog {
        try agyDialog(stem, replacing: [(old, new)])
    }

    /// A capture with each pair's old text, which must occur in it,
    /// replaced by its new text.
    private func agyDialog(_ stem: String, replacing pairs: [(String, String)]) throws -> BlockedDialog {
        var text = try ScreenFixture.text(stem)
        for (old, new) in pairs {
            try #require(text.contains(old))
            text = text.replacingOccurrences(of: old, with: new)
        }
        let result = AgyDialogParser.parse(ANSIScreenDecoder.decode(text))
        return try #require(result.dialog, "\(stem) edited parsed as \(result)")
    }

    @Test func agyQuestionsMatchByTheirTextAndTrustByNothing() throws {
        let question = try dialog("agy-41-ask-question-single-120x40")
        let asked = request(
            "q", "ask_question", "Which fruit do you prefer?", kind: .question,
            questions: [ChatQuestion(text: "Which fruit do you prefer?", options: ["Apple", "Banana"])])
        let other = request("o", "ask_question", "Which pet?", kind: .question, questions: [ChatQuestion(text: "Which pet?")])
        #expect(BlockedRequestMatch.request(for: question, in: [other, asked])?.callID == "q")

        let trust = try dialog("agy-00-trust-prompt-191x49")
        #expect(BlockedRequestMatch.request(for: trust, in: [asked, request("r", "run_command", "ls")]) == nil)
    }

    @Test func agyFileMatchesSamePathEllipsisAndMCPCalls() throws {
        let full = "/Users/developer/projects/fruits/fruits.txt"
        let editReq = request("e", "edit_file", full, kind: .fileEdit)
        let writeReq = request("w", "write_file", full, kind: .fileWrite)
        let otherReq = request("o", "edit_file", "/Users/developer/projects/other/calc.py", kind: .fileEdit)

        let pathVariants = [
            "fruits/fruits.txt",
            "./fruits/fruits.txt",
            "~/projects/fruits/fruits.txt",
            "fruits.txt",
            "/Users/developer/…/fruits/fruits.txt",
            "…/fruits/fruits.txt",
            "/Users/developer/projects/fruits/fru…",
        ]
        for shownPath in pathVariants {
            let editDialog = try agyDialog(
                "agy-47-perm-file-edit-default-120x40",
                replacing: "/Users/developer/projects/fruits/fruits.txt",
                with: shownPath)
            #expect(
                BlockedRequestMatch.request(for: editDialog, in: [otherReq, editReq])?.callID == "e",
                "Expected edit match for \(shownPath)")
            #expect(
                BlockedRequestMatch.request(for: editDialog, in: [otherReq]) == nil,
                "Unexpected edit match for \(shownPath)")
        }

        let createDialog = try agyDialog(
            "agy-99-perm-file-create-default-120x40",
            replacing: "/Users/developer/projects/fruits2/a3note.txt",
            with: "…/fruits/fruits.txt")
        #expect(BlockedRequestMatch.request(for: createDialog, in: [writeReq])?.callID == "w")

        #expect(AgyToolCall.userGatedTools.contains("call_mcp_tool"))
        let mcpScreen = ScreenFixture.synthetic([
            "\(SGR.reset)\(SGR.bold)\u{1B}[38;5;3mMCP Tool\(SGR.reset)",
            "\(SGR.reset)\u{1B}[38;5;8m" + String(repeating: "─", count: 62) + SGR.reset,
            "",
            "\(SGR.bold)Requesting permission for:\(SGR.reset)",
            "   Server: linear, Tool: create_issue",
            "",
            "\(SGR.bold)Allow this MCP tool?\(SGR.reset)",
            "> 1. Allow once",
            "  2. Deny",
            "",
            "  \(SGR.bold)↑/↓\(SGR.reset) Navigate",
            "esc to cancel",
        ])
        let mcpDialog = try #require(AgyDialogParser.parse(mcpScreen).dialog)
        let mcpReq = request("m1", "call_mcp_tool", "linear / create_issue", kind: .other)
        let mcpOther = request("m2", "call_mcp_tool", "linear / delete_issue", kind: .other)
        #expect(BlockedRequestMatch.request(for: mcpDialog, in: [mcpOther, mcpReq])?.callID == "m1")
        #expect(BlockedRequestMatch.request(for: mcpDialog, in: [mcpOther]) == nil)

        let fileAccessScreen = ScreenFixture.synthetic([
            "\(SGR.reset)\(SGR.bold)\u{1B}[38;5;3mFile access\(SGR.reset)",
            "\(SGR.reset)\u{1B}[38;5;8m" + String(repeating: "─", count: 66) + SGR.reset,
            "",
            "Read: /work/demo-repo/.git/review-gate/",
            "feat_747-phase7-estimate-sync/preflight-run.log",
            "",
            "\(SGR.bold)Allow access to this file?\(SGR.reset)",
            "> 1. Yes, allow access",
            "  2. No, deny access",
            "",
            "  \(SGR.bold)↑/↓\(SGR.reset) Navigate · \(SGR.bold)ctrl+r\(SGR.reset) Review",
        ])
        let fileAccessDialog = try #require(AgyDialogParser.parse(fileAccessScreen).dialog)
        let readReq = request(
            "r1", "read_file",
            "/work/demo-repo/.git/review-gate/feat_747-phase7-estimate-sync/preflight-run.log",
            kind: .fileRead)
        let writeSamePath = request(
            "w1", "write_file",
            "/work/demo-repo/.git/review-gate/feat_747-phase7-estimate-sync/preflight-run.log",
            kind: .fileWrite)
        let otherRead = request("r2", "read_file", "/work/demo-repo/README.md", kind: .fileRead)
        #expect(BlockedRequestMatch.request(for: fileAccessDialog, in: [otherRead, writeSamePath, readReq])?.callID == "r1")
        #expect(BlockedRequestMatch.request(for: fileAccessDialog, in: [otherRead, writeSamePath]) == nil)
    }

    @Test func questionCardsOpenInFullScreenResizableDrawerWhilePermissionsKeepStandardDefault() throws {
        let agyQuestionDialog = try dialog("agy-41-ask-question-single-120x40")
        let agyQuestionCard = BlockedCard(dialog: agyQuestionDialog, request: nil)
        #expect(agyQuestionCard.opensFullScreenDrawer)

        let agyEditDialog = try dialog("agy-47-perm-file-edit-default-120x40")
        let agyEditCard = BlockedCard(dialog: agyEditDialog, request: nil)
        #expect(!agyEditCard.opensFullScreenDrawer)

        // Question drawer: defaults to full height (~670pt), resizes smoothly down to peek or collapse.
        let questionSizing = BlockedDrawerSizing(
            standardMaxHeight: 330,
            fullMaxHeight: 670,
            defaultsToFull: true)
        #expect(questionSizing.isResizable)
        #expect(questionSizing.defaultDetent == .full)
        #expect(questionSizing.height(for: .full) == 670)
        #expect(questionSizing.peekMaxHeight < 330)
        #expect(questionSizing.toggledDetent(from: .full) == .peek)
        #expect(questionSizing.toggledDetent(from: .peek) == .full)

        // Dragging down 320pt from 670pt tracks smoothly and snaps to peek.
        #expect(questionSizing.draggedHeight(from: 670, translationY: 320) == 350)
        #expect(questionSizing.snapOutcome(from: 670, translationY: 350, predictedEndTranslationY: 380) == .detent(.peek))
        // Dragging back up from peek snaps to full.
        #expect(questionSizing.snapOutcome(from: questionSizing.peekMaxHeight, translationY: -220, predictedEndTranslationY: -280) == .detent(.full))
        // Dragging past the collapse threshold minimizes the drawer.
        #expect(questionSizing.snapOutcome(from: questionSizing.peekMaxHeight, translationY: 160, predictedEndTranslationY: 240) == .collapse)

        // Non-question card: defaults to standard height, still allows drag/toggle up to full.
        let permissionSizing = BlockedDrawerSizing(
            standardMaxHeight: 330,
            fullMaxHeight: 670,
            defaultsToFull: false)
        #expect(permissionSizing.defaultDetent == .standard)
        #expect(permissionSizing.toggledDetent(from: .standard) == .full)
        #expect(permissionSizing.toggledDetent(from: .full) == .standard)
    }
}

extension ManualClock {
    /// Parks sleeps of `shortest` or longer until time passes them, and lets
    /// shorter ones return at once.
    fileprivate func parking(from shortest: Duration) -> BlockedCardClock {
        let clock = clock
        return BlockedCardClock(
            now: clock.now,
            sleep: { [self] duration in
                if duration >= shortest { try await parkedSleep(for: duration) } else { try await clock.sleep(duration) }
            })
    }
}
