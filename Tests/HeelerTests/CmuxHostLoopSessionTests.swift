import Foundation
import HeelerSSH
import Synchronization
import Testing

@testable import Heeler

/// A host loop exec the test writes the output of.
actor ScriptedCmuxChannel: WindowsTerminalExecChannel {
    private(set) var written: [Data] = []
    private(set) var isClosed = false
    private(set) var isClosing = false
    private(set) var closeCount = 0
    private var holdsClose = false
    private var leavesReadPendingOnClose = false
    private var closes: [CheckedContinuation<Void, Never>] = []
    private var failsWrites = false
    private var holdsWrites = false
    private var held: [UUID: CheckedContinuation<Void, any Error>] = [:]
    /// The time each write was given, the script's first.
    private(set) var timeouts: [Duration] = []
    private var pending: [Data] = []
    private var ended = false
    private var reader: CheckedContinuation<Data?, any Error>?
    private var silence: Task<Void, Never>?
    private var closeReadError: (any Error)?
    private var queuedReadError: (any Error)?

    func write(_ data: Data, timeout: Duration) async throws {
        timeouts.append(timeout)
        if holdsWrites { try await stall() }
        if isClosed || failsWrites { throw TransportError.sshUnreachable(detail: "closed") }
        written.append(data)
    }

    /// Blocks as a stalled link does, until released or cancelled.
    private func stall() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                hold(id, continuation)
            }
        } onCancel: {
            Task { await self.abort(id) }
        }
    }

    private func hold(_ id: UUID, _ continuation: CheckedContinuation<Void, any Error>) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
        } else {
            held[id] = continuation
        }
    }

    private func abort(_ id: UUID) {
        held.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    var stalled: Int { held.count }

    func read(maximumBytes: Int, timeout: Duration) async throws -> Data? {
        if !pending.isEmpty { return pending.removeFirst() }
        if let queued = queuedReadError {
            queuedReadError = nil
            throw queued
        }
        if isClosed, let closeReadError { throw closeReadError }
        if ended || isClosed { return nil }
        return try await withCheckedThrowingContinuation { continuation in
            reader = continuation
            silence = Task {
                guard (try? await Task.sleep(for: timeout)) != nil else { return }
                expire()
            }
        }
    }

    func leaveReadPendingOnClose() {
        leavesReadPendingOnClose = true
    }

    func failReadsOnClose(with error: any Error) {
        closeReadError = error
    }

    func failRead(with error: any Error) {
        if let waiting = reader {
            silence?.cancel()
            reader = nil
            waiting.resume(throwing: error)
        } else {
            queuedReadError = error
        }
    }

    private func expire() {
        reader?.resume(throwing: TransportError.timedOut)
        reader = nil
    }

    private func deliver(_ data: Data?) {
        guard let waiting = reader else { return }
        silence?.cancel()
        reader = nil
        waiting.resume(returning: data)
    }

    func exitStatus(timeout: Duration) async throws -> Int32 { 0 }

    func close(timeout: Duration) async throws {
        isClosing = true
        if holdsClose { await withCheckedContinuation { closes.append($0) } }
        isClosed = true
        closeCount += 1
        if leavesReadPendingOnClose {
            return
        }
        if let closeReadError {
            if let waiting = reader {
                silence?.cancel()
                reader = nil
                waiting.resume(throwing: closeReadError)
            }
        } else {
            deliver(nil)
        }
    }

    func holdClose() { holdsClose = true }

    func releaseClose() {
        holdsClose = false
        for close in closes { close.resume() }
        closes = []
    }

    func emit(_ line: String) {
        emitRaw(Data((line + "\n").utf8))
    }

    func emitRaw(_ data: Data) {
        if reader == nil {
            pending.append(data)
        } else {
            deliver(data)
        }
    }

    /// Whether the session has read everything emitted so far.
    var isDrained: Bool { pending.isEmpty && reader != nil }

    func end() {
        ended = true
        deliver(nil)
    }

    func failWrites() { failsWrites = true }

    func holdWrites() { holdsWrites = true }

    func releaseWrites() {
        holdsWrites = false
        for write in held.values { write.resume() }
        held = [:]
    }

    /// The commands written after the script, without pings.
    func commands() -> [[String: String]] {
        written.dropFirst().compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                object["cmd"] as? String != "ping"
            else { return nil }
            return object.mapValues { "\($0)" }
        }
    }

    func script() -> String {
        String(decoding: written.first ?? Data(), as: UTF8.self)
    }

    func pings() -> Int {
        written.filter { $0 == CmuxCommand.ping }.count
    }
}

actor ScriptedCmuxExec: CmuxHostExec {
    private var channels: [ScriptedCmuxChannel]

    private var holds = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private(set) var opening = 0

    init(_ channels: [ScriptedCmuxChannel]) {
        self.channels = channels
    }

    func holdOpens() { holds = true }

    func releaseOpens() {
        holds = false
        for open in held { open.resume() }
        held = []
    }

    func runCmuxProbe(_ script: Data) async throws -> GitExecResult {
        GitExecResult(stdout: Data(), stderr: Data(), exitStatus: 0)
    }

    func openCmuxHostLoop(_ script: Data) async throws -> any WindowsTerminalExecChannel {
        guard !channels.isEmpty else { throw TransportError.sshUnreachable(detail: "no channel") }
        let channel = channels.removeFirst()
        opening += 1
        if holds { await withCheckedContinuation { held.append($0) } }
        try await channel.write(script, timeout: .seconds(1))
        return channel
    }
}

/// Real time, moved on at will.
final class SteppedClock: Sendable {
    private let stepped = Mutex(Duration.zero)

    var now: ContinuousClock.Instant { ContinuousClock.now.advanced(by: stepped.withLock { $0 }) }

    func advance(_ duration: Duration) {
        stepped.withLock { $0 += duration }
    }
}

@Suite(.timeLimit(.minutes(1))) struct CmuxHostLoopSessionTests {
    private static let surface = CmuxWireVectors.surface
    private static let first = CmuxAttachment(surfaceID: surface, id: String(repeating: "a", count: 32))
    private static let second = CmuxAttachment(surfaceID: surface, id: String(repeating: "b", count: 32))
    private static let connected = #"{"t":"connected","gen":1,"socket":"/s","now":500}"#

    private final class Started {
        let session: CmuxHostLoopSession
        let channel: ScriptedCmuxChannel
        var events: AsyncThrowingStream<CmuxEvent, any Error>.Iterator

        init(
            session: CmuxHostLoopSession, channel: ScriptedCmuxChannel,
            events: AsyncThrowingStream<CmuxEvent, any Error>
        ) {
            self.session = session
            self.channel = channel
            self.events = events.makeAsyncIterator()
        }

        func next() async throws -> CmuxEvent? {
            try await events.next()
        }
    }

    private func start(
        _ channel: ScriptedCmuxChannel = ScriptedCmuxChannel(),
        viewports: CmuxViewportLedger = CmuxViewportLedger(),
        pingInterval: Duration = .seconds(60),
        silenceLimit: Duration = .seconds(30),
        replyLimit: Duration = .seconds(30),
        clock: SteppedClock = SteppedClock(),
        logSpool: AppLogSpool = .shared
    ) async throws -> Started {
        let session = CmuxHostLoopSession(
            exec: ScriptedCmuxExec([channel]), viewports: viewports, pingInterval: pingInterval,
            silenceLimit: silenceLimit, replyLimit: replyLimit, now: { clock.now }, logSpool: logSpool)
        return Started(session: session, channel: channel, events: try await session.events())
    }

    private func connect(_ started: Started) async throws {
        await started.channel.emit(Self.connected)
        #expect(try await started.next() == .connected(generation: 1, socket: "/s"))
    }

    private func written(
        _ count: Int, to channel: ScriptedCmuxChannel, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> [[String: String]] {
        try await eventually("\(count) commands written", sourceLocation: sourceLocation) {
            await channel.commands().count >= count
        }
        return await channel.commands()
    }

    private func drained(_ channel: ScriptedCmuxChannel, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("the channel drained", sourceLocation: sourceLocation) { await channel.isDrained }
    }

    private func ok(_ id: Int, _ attachment: CmuxAttachment, extra: String = "") -> String {
        #"{"t":"result","id":\#(id),"ok":true,"surface_id":"\#(attachment.surfaceID)""#
            + #","attachment":"\#(attachment.id)","now":500\#(extra)}"#
    }

    private func refused(_ id: Int, _ code: String) -> String {
        #"{"t":"result","id":\#(id),"ok":false,"now":500,"error":{"code":"\#(code)","message":"m"}}"#
    }

    private func detached(_ attachment: CmuxAttachment, _ reason: String) -> String {
        #"{"t":"detached","gen":1,"surface_id":"\#(attachment.surfaceID)""#
            + #","attachment":"\#(attachment.id)","reason":"\#(reason)"}"#
    }

    private func attach(_ started: Started, id: Int = 1, as attachment: CmuxAttachment = first) async throws {
        let session = started.session
        async let reply = session.send(.attach(surfaceID: attachment.surfaceID))
        _ = try await written(id, to: started.channel)
        await started.channel.emit(ok(id, attachment))
        #expect(try await reply.attachment == attachment)
    }

    private func failure(_ operation: () async throws -> CmuxReply) async -> CmuxFailure? {
        do {
            _ = try await operation()
            return nil
        } catch {
            return error as? CmuxFailure
        }
    }

    private var input: CmuxCommand {
        .input(Self.first, text: "ls\r", paste: false)
    }

    private func everyCommand(of attachment: CmuxAttachment) -> [CmuxCommand] {
        [
            .input(attachment, text: "a", paste: false), .key(attachment, .enter),
            .viewport(attachment, columns: 50, rows: 30), .settle(attachment),
            .scroll(attachment, lines: 1, column: 0, row: 0), .click(attachment, column: 0, row: 0),
            .wheel(attachment, up: true, column: 0, row: 0), .closeSurface(attachment, force: true), .detach(attachment),
        ]
    }

    @Test func nothingIsSentBeforeCmuxAnswers() async throws {
        let started = try await start()
        #expect(await failure { try await started.session.send(input) } == .notConnected)
        #expect(await started.channel.commands().isEmpty)
    }

    @Test func nothingIsSentWhileCmuxIsUnavailableOrAfterwards() async throws {
        let started = try await start()
        try await connect(started)
        await started.channel.emit(#"{"t":"unavailable","reason":"not_running","detail":""}"#)
        _ = try await started.next()
        #expect(await failure { try await started.session.send(.attach(surfaceID: Self.surface)) } == .notConnected)
        await started.channel.emit(#"{"t":"connected","gen":2,"socket":"/s","now":501}"#)
        _ = try await started.next()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await started.channel.commands().isEmpty)
    }

    @Test func theLoopIsStartedUnderTheLedgersName() async throws {
        let ledger = CmuxViewportLedger(client: "phone-1")
        let started = try await start(viewports: ledger)
        #expect(await started.channel.script().hasSuffix("loop 'phone-1'\n}\n"))
        #expect(CmuxViewportLedger().client != CmuxViewportLedger().client)
    }

    @Test func aReplyAnswersItsCommand() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        let (session, command) = (started.session, input)
        async let reply = session.send(command)
        let commands = try await written(2, to: started.channel)
        #expect(commands[1]["cmd"] == "input")
        #expect(commands[1]["gen"] == "1")
        #expect(commands[1]["id"] == "2")
        #expect(commands[1]["attachment"] == Self.first.id)
        await started.channel.emit(ok(2, Self.first, extra: #","queued":true"#))
        #expect(try await reply.queued)
    }

    @Test func aCommandExpiresOnTheHostsClockWhenTheCallerStopsWaiting() async throws {
        let started = try await start(replyLimit: .seconds(20))
        try await connect(started)
        let session = started.session
        async let outcome = failure { try await session.send(.createTerminal(workspaceID: nil)) }
        let first = try #require(Double(try await written(1, to: started.channel)[0]["deadline"] ?? ""))
        // A twentieth short of the caller's wait.
        #expect(first > 518 && first <= 519.5)
        await started.channel.emit(refused(1, "invalid"))
        _ = await outcome
        // A later, less delayed reading of the Host's clock wins.
        await started.channel.emit(#"{"t":"alive","now":900}"#)
        await started.channel.emit(#"{"t":"alive","now":700}"#)
        try await drained(started.channel)
        async let again = failure { try await session.send(.createTerminal(workspaceID: nil)) }
        let second = try #require(Double(try await written(2, to: started.channel)[1]["deadline"] ?? ""))
        #expect(second > 918 && second <= 919.5)
        await started.channel.emit(refused(2, "invalid"))
        _ = await again
    }

    @Test func aCommandStillWaitingToBeWrittenWhenItExpiresIsNeverWritten() async throws {
        let started = try await start(replyLimit: .milliseconds(80))
        try await connect(started)
        try await attach(started)
        await started.channel.holdWrites()
        let (session, command) = (started.session, input)
        let stuck = Task { await failure { try await session.send(command) } }
        try await Task.sleep(for: .milliseconds(20))
        let waiting = Task { await failure { try await session.send(command) } }
        #expect(await stuck.value == .deliveryUnknown)
        #expect(await waiting.value == .notConnected)
        await started.channel.releaseWrites()
        try await Task.sleep(for: .milliseconds(80))
        // Neither goes out late: the one being written was given up with its exec.
        #expect(await started.channel.commands().count == 1)
        #expect(await started.channel.isClosed)
    }

    /// Stands in for a task that is busy until it is cancelled, for at most ten seconds so that a
    /// test which ends early without cancelling it cannot leave it spinning.
    private static func spinUntilCancelled() async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !Task.isCancelled, ContinuousClock.now < deadline { await Task.yield() }
    }

    /// Waits a bounded time for a condition; on the deadline it records what was not met at the
    /// caller's line and ends the test, so a missing condition fails instead of holding a run.
    private func eventually(
        _ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool
    ) async throws {
        let met = try await soon(condition)
        try #require(met, "Timed out waiting for \(what).", sourceLocation: sourceLocation)
    }

    /// Waits a bounded time for what should happen at once.
    private func soon(_ condition: () async -> Bool) async throws -> Bool {
        for _ in 0..<1000 {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// How a send ended, or nil while it has not.
    private final class Outcome: Sendable {
        private let ended = Mutex<String?>(nil)
        var value: String? { ended.withLock { $0 } }

        func record(_ text: String) {
            ended.withLock { $0 = text }
        }
    }

    private func sending(
        _ command: CmuxCommand, on session: CmuxHostLoopSession, withdrawal: CmuxCancellation? = nil
    ) -> (Task<Void, Never>, Outcome) {
        let outcome = Outcome()
        let task = Task {
            do {
                _ = try await session.send(command, withdrawal: withdrawal)
                outcome.record("sent")
            } catch is CancellationError {
                outcome.record("cancelled")
            } catch {
                outcome.record("\(error as? CmuxFailure == .deliveryUnknown ? "unknown" : "\(error)")")
            }
        }
        return (task, outcome)
    }

    private func stalledSend(_ started: Started) async throws -> (Task<Void, Never>, Outcome) {
        await started.channel.holdWrites()
        let first = sending(input, on: started.session)
        #expect(try await soon { await started.channel.stalled == 1 })
        return first
    }

    @Test func aCancelledCommandStillWaitingToBeWrittenIsNeverWritten() async throws {
        let started = try await start(replyLimit: .seconds(5))
        try await connect(started)
        try await attach(started)
        let first = try await stalledSend(started)
        let second = sending(.key(Self.first, .enter), on: started.session)
        #expect(try await soon { await started.session.pendingCount == 2 })
        second.0.cancel()
        #expect(try await soon { second.1.value != nil })
        #expect(second.1.value == "cancelled")
        await started.channel.releaseWrites()
        _ = try await written(2, to: started.channel)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await started.channel.commands().map { $0["cmd"] } == ["attach", "input"])
        #expect(!(await started.channel.isClosed))
        first.0.cancel()
    }

    @Test func aTaskAlreadyCancelledSendsNothing() async throws {
        let started = try await start(replyLimit: .seconds(5))
        try await connect(started)
        try await attach(started)
        let (session, command) = (started.session, input)
        let task = Task {
            await Self.spinUntilCancelled()
            return try await session.send(command)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await started.channel.commands().count == 1)
    }

    @Test func cancellingACommandAlreadyWrittenReadsAsUnknownAtOnce() async throws {
        let started = try await start(replyLimit: .seconds(5))
        try await connect(started)
        try await attach(started)
        let sent = sending(input, on: started.session)
        _ = try await written(2, to: started.channel)
        sent.0.cancel()
        #expect(try await soon { sent.1.value != nil })
        #expect(sent.1.value == "unknown")
        #expect(!(await started.channel.isClosed))
    }

    @Test func cancellingTheCommandBeingWrittenEndsTheExec() async throws {
        let started = try await start(replyLimit: .seconds(5))
        try await connect(started)
        try await attach(started)
        let sent = try await stalledSend(started)
        sent.0.cancel()
        #expect(try await soon { sent.1.value != nil })
        #expect(sent.1.value == "unknown")
        #expect(try await soon { await started.channel.isClosed })
        await started.channel.releaseWrites()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await started.channel.commands().count == 1)
    }

    @Test func aLineThatDidNotGoWholeEndsTheExec() async throws {
        let started = try await start(replyLimit: .seconds(5))
        try await connect(started)
        await started.channel.failWrites()
        #expect(
            await failure { try await started.session.send(.createTerminal(workspaceID: nil)) } == .deliveryUnknown)
        #expect(try await soon { await started.channel.isClosed })
    }

    private func deadline(of started: Started, command number: Int) async throws -> Double {
        let session = started.session
        async let outcome = failure { try await session.send(.createTerminal(workspaceID: nil)) }
        let line = try await written(number, to: started.channel)[number - 1]
        await started.channel.emit(refused(number, "invalid"))
        _ = await outcome
        return try #require(Double(line["deadline"] ?? ""))
    }

    /// A pane tells a quiet link from a dead one by the line the Host sends every five seconds.
    @Test(.timeLimit(.minutes(1))) func theHostsAliveLineReachesTheReader() async throws {
        let started = try await start()
        try await connect(started)
        await started.channel.emit(#"{"t":"alive","now":500}"#)
        await started.channel.emit(#"{"t":"alive","now":505}"#)
        try await drained(started.channel)
        #expect(try await started.next() == .alive)
        await started.channel.emit(#"{"t":"alive","now":510}"#)
        #expect(try await started.next() == .alive)
    }

    /// A phone's clock that runs fast would otherwise keep an old, higher reading of the Host's
    /// clock, and give commands longer on the Host than their callers wait.
    @Test func aClockThatDriftsApartStopsInflatingDeadlines() async throws {
        let clock = SteppedClock()
        let started = try await start(replyLimit: .seconds(20), clock: clock)
        try await connect(started)
        // Ten hours on, the Host's clock has gained 1.8 s less than this one.
        clock.advance(.seconds(36_000))
        await started.channel.emit(#"{"t":"alive","now":36498.2}"#)
        try await drained(started.channel)
        let sent = try await deadline(of: started, command: 1)
        #expect(sent > 36516.5 && sent <= 36517.7)
    }

    /// One delayed line says little about the Host's clock.
    @Test func aLateLineMovesTheHostsClockByNoMoreThanItsDrift() async throws {
        let clock = SteppedClock()
        let started = try await start(replyLimit: .seconds(20), clock: clock)
        try await connect(started)
        clock.advance(.seconds(10))
        await started.channel.emit(#"{"t":"alive","now":501}"#)
        try await drained(started.channel)
        let sent = try await deadline(of: started, command: 1)
        #expect(sent > 528.9 && sent <= 529.1)
    }

    @Test func aWriteGetsOnlyTheTimeItsCommandHasLeft() async throws {
        let clock = SteppedClock()
        let started = try await start(replyLimit: .seconds(30), clock: clock)
        try await connect(started)
        try await attach(started)
        let first = try await stalledSend(started)
        let second = sending(.key(Self.first, .enter), on: started.session)
        #expect(try await soon { await started.session.pendingCount == 2 })
        clock.advance(.seconds(7))
        await started.channel.releaseWrites()
        _ = try await written(3, to: started.channel)
        let timeout = try #require(await started.channel.timeouts.last)
        #expect(timeout > .seconds(22) && timeout <= .seconds(23))
        first.0.cancel()
        second.0.cancel()
    }

    @Test func aCommandWhoseTimeRanOutBeforeItsTurnIsNotWritten() async throws {
        let clock = SteppedClock()
        let started = try await start(replyLimit: .seconds(30), clock: clock)
        try await connect(started)
        try await attach(started)
        let first = try await stalledSend(started)
        let second = sending(.key(Self.first, .enter), on: started.session)
        #expect(try await soon { await started.session.pendingCount == 2 })
        clock.advance(.seconds(31))
        await started.channel.releaseWrites()
        #expect(try await soon { second.1.value != nil })
        #expect(second.1.value == "notConnected")
        #expect(await started.channel.commands().count == 2)
        first.0.cancel()
    }

    private static let releases: [CmuxCommand] = [.detach(first), .clearViewport(first)]

    /// A size given back late is still given back, so no release is dropped for being late.
    @Test(arguments: releases)
    func aReleaseGivenUpWhileWaitingItsTurnIsStillWritten(release: CmuxCommand) async throws {
        let clock = SteppedClock()
        let started = try await start(replyLimit: .seconds(30), clock: clock)
        try await connect(started)
        try await attach(started)
        let first = try await stalledSend(started)
        let waiting = sending(release, on: started.session)
        #expect(try await soon { await started.session.pendingCount == 2 })
        waiting.0.cancel()
        // It may yet be sent, so the caller is not told that nothing was.
        #expect(try await soon { waiting.1.value == "unknown" })
        clock.advance(.seconds(31))
        await started.channel.releaseWrites()
        let commands = try await written(3, to: started.channel)
        #expect(commands[2]["attachment"] == Self.first.id)
        #expect(await started.channel.timeouts.last == .seconds(30))
        first.0.cancel()
    }

    @Test(arguments: releases)
    func aReleaseWhoseReplyLimitPassesIsNotTakenBack(release: CmuxCommand) async throws {
        let started = try await start(replyLimit: .milliseconds(100))
        try await connect(started)
        try await attach(started)
        await started.channel.holdWrites()
        // One being written, and one behind it.
        let writing = sending(release, on: started.session)
        #expect(try await soon { await started.channel.stalled == 1 })
        let behind = sending(.clearViewport(Self.second), on: started.session)
        #expect(try await soon { writing.1.value == "unknown" && behind.1.value == "unknown" })
        #expect(!(await started.channel.isClosed))
        await started.channel.releaseWrites()
        let commands = try await written(3, to: started.channel)
        #expect(commands.dropFirst().compactMap { $0["attachment"] } == [Self.first.id, Self.second.id])
    }

    @Test(arguments: releases)
    func aCancelledTaskStillSendsARelease(release: CmuxCommand) async throws {
        let started = try await start(replyLimit: .seconds(5))
        try await connect(started)
        try await attach(started)
        let session = started.session
        let task = Task {
            await Self.spinUntilCancelled()
            return try await session.send(release)
        }
        task.cancel()
        _ = await task.result
        let commands = try await written(2, to: started.channel)
        #expect(commands[1]["attachment"] == Self.first.id)
    }

    @Test func aReleaseIsNotRefusedAsOneCommandTooMany() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        await started.channel.holdWrites()
        let (session, command) = (started.session, input)
        let sends = (0..<CmuxHostLoopSession.pendingLimit).map { _ in
            Task { _ = try? await session.send(command) }
        }
        #expect(try await soon { await session.pendingCount == CmuxHostLoopSession.pendingLimit })
        let release = sending(.detach(Self.first), on: session)
        #expect(try await soon { await session.pendingCount == CmuxHostLoopSession.pendingLimit + 1 })
        #expect(release.1.value == nil)
        await started.channel.end()
        await started.channel.releaseWrites()
        for send in sends { await send.value }
        await release.0.value
    }

    @Test func theCommandsWaitingAreBounded() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        await started.channel.holdWrites()
        let (session, command) = (started.session, input)
        let sends = (0..<CmuxHostLoopSession.pendingLimit).map { _ in
            Task { _ = try? await session.send(command) }
        }
        try await eventually("the pending limit") { await session.pendingCount >= CmuxHostLoopSession.pendingLimit }
        #expect(await failure { try await session.send(command) }?.code == .busy)
        await started.channel.end()
        await started.channel.releaseWrites()
        for send in sends { await send.value }
    }

    @Test func aWriteTheHostCannotConfirmReadsAsUnknownNotAsRefused() async throws {
        let started = try await start()
        try await connect(started)
        let session = started.session
        async let outcome = failure { try await session.send(.createTerminal(workspaceID: nil)) }
        _ = try await written(1, to: started.channel)
        await started.channel.emit(refused(1, "unknown_delivery"))
        #expect(await outcome == .deliveryUnknown)
    }

    @Test func anErrorReplyThrowsIt() async throws {
        let started = try await start()
        try await connect(started)
        let session = started.session
        async let outcome = failure { try await session.send(.attach(surfaceID: Self.surface)) }
        _ = try await written(1, to: started.channel)
        await started.channel.emit(refused(1, "not_found"))
        #expect(await outcome == .command(CmuxCommandError(code: .notFound, message: "m")))
        #expect(await failure { try await session.send(input) }?.code == .notAttached)
    }

    @Test func onlyTheCurrentAttachmentIsSentFor() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        try await attach(started, id: 2, as: Self.second)
        for command in everyCommand(of: Self.first) {
            #expect(await failure { try await started.session.send(command) }?.code == .notAttached, "\(command)")
        }
        #expect(await started.channel.commands().count == 2)
        let session = started.session
        async let reply = session.send(.settle(Self.second))
        #expect(try await written(3, to: started.channel)[2]["cmd"] == "settle")
        await started.channel.emit(ok(3, Self.second))
        _ = try await reply
        // A barrier leaves the attachment as it was.
        let input = CmuxCommand.input(Self.second, text: "a", paste: false)
        async let typed = session.send(input)
        #expect(try await written(4, to: started.channel)[3]["attachment"] == Self.second.id)
        await started.channel.emit(ok(4, Self.second))
        _ = try await typed
    }

    @Test(arguments: ["closed", "revoked", "disconnected"])
    func aDetachedTerminalReceivesNothingMore(reason: String) async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        await started.channel.emit(detached(Self.first, reason))
        _ = try await started.next()
        for command in everyCommand(of: Self.first) {
            #expect(await failure { try await started.session.send(command) }?.code == .notAttached)
        }
        #expect(await started.channel.commands().count == 1)
    }

    @Test func theEndOfAReplacedAttachmentLeavesTheNewOne() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        try await attach(started, id: 2, as: Self.second)
        await started.channel.emit(detached(Self.first, "closed"))
        _ = try await started.next()
        let session = started.session
        async let reply = session.send(.settle(Self.second))
        _ = try await written(3, to: started.channel)
        await started.channel.emit(ok(3, Self.second))
        _ = try await reply
    }

    @Test func aCommandForAnEarlierConnectionIsRefused() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        await started.channel.emit(#"{"t":"connected","gen":2,"socket":"/s","now":502}"#)
        _ = try await started.next()
        #expect(await failure { try await started.session.send(input, generation: 1) }?.code == .stale)
        #expect(await failure { try await started.session.send(input) }?.code == .notAttached)
        #expect(await started.channel.commands().count == 1)
    }

    @Test func aCommandCutOffByTheEndOfTheExecIsUnknownAndNotRepeated() async throws {
        let first = ScriptedCmuxChannel()
        let second = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([first, second]))
        let started = Started(session: session, channel: first, events: try await session.events())
        try await connect(started)
        async let outcome = failure { try await session.send(.createTerminal(workspaceID: nil)) }
        _ = try await written(1, to: first)
        await first.end()
        #expect(await outcome == .deliveryUnknown)
        #expect(try await started.next() == nil)
        #expect(await failure { try await session.send(.createTerminal(workspaceID: nil)) } == .notConnected)

        let again = Started(session: session, channel: second, events: try await session.events())
        try await connect(again)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await second.commands().isEmpty)
    }

    @Test func anUnansweredCommandIsUnknown() async throws {
        let started = try await start(replyLimit: .milliseconds(50))
        try await connect(started)
        #expect(
            await failure { try await started.session.send(.createTerminal(workspaceID: nil)) } == .deliveryUnknown)
        #expect(await started.channel.commands().count == 1)
    }

    @Test func aFailedWriteIsUnknown() async throws {
        let started = try await start()
        try await connect(started)
        await started.channel.failWrites()
        #expect(
            await failure { try await started.session.send(.createTerminal(workspaceID: nil)) } == .deliveryUnknown)
    }

    @Test func commandsReachTheHostInTheOrderSent() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        await started.channel.holdWrites()
        let session = started.session
        var sends: [Task<Void, Never>] = []
        for index in 0..<20 {
            let command = CmuxCommand.input(Self.first, text: "\(index)", paste: false)
            sends.append(Task { _ = try? await session.send(command) })
            try await eventually("send \(index) pending") { await session.pendingCount >= index + 1 }
        }
        await started.channel.releaseWrites()
        let texts = try await written(21, to: started.channel).dropFirst().compactMap { $0["text"] }
        #expect(texts == (0..<20).map(String.init))
        await started.channel.end()
        for send in sends { await send.value }
    }

    @Test func aSlowReaderGetsTheLatestScreenOfEachAttachmentAndEveryOtherEvent() async throws {
        let other = CmuxAttachment(
            surfaceID: "22222222-2222-4222-8222-222222222222", id: String(repeating: "c", count: 32))
        let started = try await start()
        try await connect(started)
        func grid(_ attachment: CmuxAttachment, _ number: Int) -> String {
            #"{"t":"grid","gen":1,"surface_id":"\#(attachment.surfaceID)","attachment":"\#(attachment.id)""#
                + #","seq":\#(number),"grid":{"columns":\#(number),"rows":1}}"#
        }
        func inventory(_ title: String) -> String {
            #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"w","title":"\#(title)"}]}"#
        }
        await started.channel.emit(inventory("old"))
        for number in 1...50 {
            await started.channel.emit(grid(Self.first, number))
            await started.channel.emit(grid(other, number))
        }
        await started.channel.emit(detached(other, "closed"))
        await started.channel.emit(inventory("new"))
        await started.channel.emit(grid(Self.first, 51))
        await started.channel.end()
        try await Task.sleep(for: .milliseconds(100))

        struct Size: Decodable { let columns: Int }
        var seen: [String] = []
        while let event = try await started.next() {
            switch event {
            case .grid(let frame):
                seen.append("grid \(frame.attachment.id.prefix(1)) \(try frame.decodeGrid(Size.self).columns)")
            case .detached(_, let attachment, _): seen.append("detached \(attachment.id.prefix(1))")
            case .inventory(_, let inventory): seen.append("inventory \(inventory.workspaces[0].title)")
            default: seen.append("other")
            }
        }
        #expect(seen == ["grid a 51", "detached c", "inventory new"])
    }

    @Test(arguments: ["foreground", "status", "program", "pane absent", "same agent"])
    func aSlowReaderKeepsOnlyContinuousAgentReportsWhenInventoriesCoalesce(change: String) async throws {
        let started = try await start()
        try await connect(started)
        let pane = Self.surface
        let other = "22222222-2222-4222-8222-222222222222"
        func terminal(_ id: String, pid: Int = 42, program: String = "claude", state: String = "working") -> String {
            #"{"id":"\#(id)","foreground_pid":\#(pid),"agent_source":"\#(program)","agent_state":"\#(state)"}"#
        }
        func inventory(_ first: String?, title: String) -> String {
            let panes = [first, terminal(other, pid: 74)].compactMap { $0 }.joined(separator: ",")
            return #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"00000000-0000-4000-8000-000000000001","title":"\#(title)","terminals":[\#(panes)]}]}"#
        }
        await started.channel.emit(inventory(terminal(pane), title: "first"))
        guard case .inventory = try await started.next() else {
            Issue.record("Expected the initial inventory with PID 42")
            return
        }
        let intermediate: String? = switch change {
        case "foreground": terminal(pane, pid: 99)
        case "status": terminal(pane, state: "idle")
        case "program": terminal(pane, program: "omp")
        case "pane absent": nil
        default: terminal(pane)
        }
        // Leave the event reader parked outside next() while the session queues
        // the interruption, the return to PID 42, and a further identical report.
        await started.channel.emit(inventory(intermediate, title: "away"))
        let stale = inventory(nil, title: "old connection").replacingOccurrences(of: #""gen":1"#, with: #""gen":0"#)
        await started.channel.emit(stale)
        await started.channel.emit(inventory(terminal(pane), title: "back"))
        await started.channel.emit(inventory(terminal(pane), title: "latest"))
        try await drained(started.channel)
        await started.channel.end()
        guard case .inventory(_, let latest) = try await started.next() else {
            Issue.record("Expected one coalesced inventory")
            return
        }
        #expect(latest.workspaces.first?.title == "latest")
        let expected: Set<String> = ["same agent", "status"].contains(change) ? [pane, other] : [other]
        #expect(latest.continuousAgentPanes == expected)
        #expect(try await started.next() == nil)
        #expect(await started.channel.commands().isEmpty)
    }

    @Test func aSlowReaderHoldsNoScreenOfAnEndedAttachmentOrConnection() async throws {
        let started = try await start()
        try await connect(started)
        func grid(_ attachment: CmuxAttachment) -> String {
            #"{"t":"grid","gen":1,"surface_id":"\#(attachment.surfaceID)","attachment":"\#(attachment.id)""#
                + #","seq":1,"grid":{"columns":1,"rows":1}}"#
        }
        let elsewhere = CmuxAttachment(
            surfaceID: "22222222-2222-4222-8222-222222222222", id: String(repeating: "c", count: 32))
        /// What waits for a reader that was away, up to a marker sent after it.
        func seen() async throws -> [String] {
            await started.channel.emit(detached(elsewhere, "closed"))
            try await drained(started.channel)
            try await Task.sleep(for: .milliseconds(50))
            var seen: [String] = []
            while let event = try await started.next() {
                switch event {
                case .grid(let frame): seen.append("grid \(frame.attachment.id.prefix(1))")
                case .detached: return seen
                case .connected: seen.append("connected")
                case .unavailable: seen.append("unavailable")
                default: seen.append("other")
                }
            }
            return seen
        }
        // A later attachment of the surface paints.
        await started.channel.emit(grid(Self.first))
        await started.channel.emit(grid(Self.second))
        let replaced = try await seen()
        #expect(replaced == ["grid b"])
        // The connection the screen came from is gone.
        await started.channel.emit(grid(Self.first))
        await started.channel.emit(#"{"t":"unavailable","reason":"not_running","detail":""}"#)
        let lost = try await seen()
        #expect(lost == ["unavailable"])
        await started.channel.emit(grid(Self.first))
        await started.channel.emit(#"{"t":"connected","gen":2,"socket":"/s","now":502}"#)
        let again = try await seen()
        #expect(again == ["connected"])
    }

    @Test func pingsKeepTheLoopAliveOnceItHasSpoken() async throws {
        let started = try await start(pingInterval: .milliseconds(20))
        try await Task.sleep(for: .milliseconds(80))
        #expect(await started.channel.written.count == 1)
        try await connect(started)
        try await eventually("three pings") { await started.channel.pings() >= 3 }
    }

    @Test func aSilentLoopIsLost() async throws {
        let started = try await start(silenceLimit: .milliseconds(50))
        await #expect(throws: TransportError.self) { try await started.next() }
        #expect(await started.channel.isClosed)
    }

    @Test func lettingGoOfTheStreamClosesTheExec() async throws {
        let channel = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([channel]))
        do {
            _ = try await session.events()
        }
        try await eventually("the exec closed") { await channel.isClosed }
        #expect(await failure { try await session.send(input) } == .notConnected)
    }

    @Test func cancellingTheReaderClosesTheExec() async throws {
        let channel = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([channel]))
        let events = try await session.events()
        let reading = Task {
            for try await _ in events {}
        }
        defer { reading.cancel() }
        try await Task.sleep(for: .milliseconds(20))
        reading.cancel()
        try await eventually("the exec closed") { await channel.isClosed }
        _ = await reading.result
    }

    /// A reader cancelled while it renders, not while it waits.
    @Test(arguments: [0, 1])
    func cancellingABusyReaderClosesTheExec(eventsRead: Int) async throws {
        let channel = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([channel]))
        let events = try await session.events()
        let busy = Outcome()
        let reading = Task {
            if eventsRead == 0 {
                busy.record("busy")
                await Self.spinUntilCancelled()
            }
            for try await _ in events {
                busy.record("busy")
                await Self.spinUntilCancelled()
            }
        }
        defer { reading.cancel() }
        await channel.emit(Self.connected)
        #expect(try await soon { busy.value != nil })
        reading.cancel()
        #expect(try await soon { await channel.isClosed })
        _ = await reading.result
        _ = events
    }

    @Test func stoppingEndsAnExecStillOpening() async throws {
        let channel = ScriptedCmuxChannel()
        let exec = ScriptedCmuxExec([channel])
        await exec.holdOpens()
        let session = CmuxHostLoopSession(exec: exec)
        let opening = Task { try await session.events() }
        #expect(try await soon { await exec.opening == 1 })
        await session.stop()
        await exec.releaseOpens()
        await #expect(throws: CancellationError.self) { _ = try await opening.value }
        #expect(await channel.isClosed)
    }

    /// A loop retires whichever of its client started before it, so an exec launched after its
    /// replacement would end the replacement.
    @Test func anOpenOvertakenWhileTheEarlierExecClosesLaunchesNothing() async throws {
        let channels = [ScriptedCmuxChannel(), ScriptedCmuxChannel(), ScriptedCmuxChannel()]
        let exec = ScriptedCmuxExec(channels)
        let session = CmuxHostLoopSession(exec: exec)
        let earlier = try await session.events()
        await channels[0].holdClose()
        let overtaken = Task { try await session.events() }
        #expect(try await soon { await channels[0].isClosing })
        let current = Task { try await session.events() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await exec.opening == 1)
        await channels[0].releaseClose()
        await #expect(throws: CancellationError.self) { _ = try await overtaken.value }
        let stream = try await current.value
        #expect(await exec.opening == 2)
        #expect(!(await channels[1].isClosed))
        _ = (earlier, stream)
    }

    @Test func anOpenWaitsForTheOneBeforeItAndItsExecToClose() async throws {
        let channels = [ScriptedCmuxChannel(), ScriptedCmuxChannel()]
        let exec = ScriptedCmuxExec(channels)
        await exec.holdOpens()
        let session = CmuxHostLoopSession(exec: exec)
        let earlier = Task { try await session.events() }
        #expect(try await soon { await exec.opening == 1 })
        let later = Task { try await session.events() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await exec.opening == 1)
        await channels[0].holdClose()
        await exec.releaseOpens()
        #expect(try await soon { await channels[0].isClosing })
        try await Task.sleep(for: .milliseconds(50))
        #expect(await exec.opening == 1)
        await channels[0].releaseClose()
        await #expect(throws: CancellationError.self) { _ = try await earlier.value }
        let stream = try await later.value
        #expect(await exec.opening == 2)
        #expect(!(await channels[1].isClosed))
        _ = stream
    }

    @Test func aScrollThatHasNotStartedOutByItsTimeIsDropped() async throws {
        let clock = SteppedClock()
        let started = try await start(replyLimit: .seconds(30), clock: clock)
        try await connect(started)
        try await attach(started)
        let first = try await stalledSend(started)
        let scroll = CmuxCommand.scroll(
            Self.first, lines: 1, column: 0, row: 0, sendBy: clock.now.advanced(by: .milliseconds(200)))
        let second = sending(scroll, on: started.session)
        #expect(try await soon { await started.session.pendingCount == 2 })
        clock.advance(.milliseconds(300))
        await started.channel.releaseWrites()
        #expect(try await soon { second.1.value != nil })
        #expect(second.1.value == "notConnected")
        #expect(await started.channel.commands().map { $0["cmd"] } == ["attach", "input"])
        #expect(!(await started.channel.isClosed))
        first.0.cancel()
    }

    @Test func aWithdrawnScrollStillWaitingToBeWrittenIsNeverWritten() async throws {
        let started = try await start(replyLimit: .seconds(30))
        try await connect(started)
        try await attach(started)
        let first = try await stalledSend(started)
        let withdrawal = CmuxCancellation()
        let second = sending(.scroll(Self.first, lines: 1, column: 0, row: 0), on: started.session, withdrawal: withdrawal)
        #expect(try await soon { await started.session.pendingCount == 2 })
        withdrawal.cancel()
        await started.channel.releaseWrites()
        #expect(try await soon { second.1.value != nil })
        #expect(second.1.value == "cancelled")
        #expect(await started.channel.commands().map { $0["cmd"] } == ["attach", "input"])
        #expect(!(await started.channel.isClosed))
        first.0.cancel()
    }

    @Test func aScrollWithdrawnWhileItsLineIsBeingWrittenFinishesWholeAndKeepsTheConnection() async throws {
        let started = try await start(replyLimit: .seconds(30))
        try await connect(started)
        try await attach(started)
        await started.channel.holdWrites()
        let withdrawal = CmuxCancellation()
        let sent = sending(.scroll(Self.first, lines: 1, column: 0, row: 0), on: started.session, withdrawal: withdrawal)
        #expect(try await soon { await started.channel.stalled == 1 })
        withdrawal.cancel()
        await started.channel.releaseWrites()
        let lines = try await written(2, to: started.channel)
        #expect(lines.map { $0["cmd"] } == ["attach", "scroll"])
        #expect(!(await started.channel.isClosed))
        await started.channel.emit(ok(2, Self.first))
        #expect(try await soon { sent.1.value == "sent" })
    }

    @Test func aWheelThatHasNotStartedOutByItsTimeIsDroppedAndOneThatHasCarriesTheHostsDeadline() async throws {
        let clock = SteppedClock()
        let started = try await start(replyLimit: .seconds(30), clock: clock)
        try await connect(started)
        try await attach(started)
        let first = try await stalledSend(started)
        let wheel = CmuxCommand.wheel(
            Self.first, up: true, column: 0, row: 0, sendBy: clock.now.advanced(by: .milliseconds(200)))
        let second = sending(wheel, on: started.session)
        #expect(try await soon { await started.session.pendingCount == 2 })
        clock.advance(.milliseconds(300))
        await started.channel.releaseWrites()
        #expect(try await soon { second.1.value != nil })
        #expect(second.1.value == "notConnected")
        #expect(await started.channel.commands().map { $0["cmd"] } == ["attach", "input"])
        first.0.cancel()
    }

    @Test func aScrollsTimeShortensTheHostsDeadlineButNotItsWrite() async throws {
        let clock = SteppedClock()
        let started = try await start(replyLimit: .seconds(30), clock: clock)
        try await connect(started)
        try await attach(started)
        let scroll = CmuxCommand.scroll(
            Self.first, lines: 1, column: 0, row: 0, sendBy: clock.now.advanced(by: .milliseconds(200)))
        let sent = sending(scroll, on: started.session)
        let line = try await written(2, to: started.channel)[1]
        let deadline = try #require(Double(line["deadline"] ?? ""))
        // The upper bound leaves room for the real time since the Host's clock was read.
        #expect(deadline > 500.5 && deadline <= 503)
        let timeout = try #require(await started.channel.timeouts.last)
        #expect(timeout > .seconds(29))
        sent.0.cancel()
    }

    @Test(arguments: ["not_owner", "no_mouse"])
    func aRefusedResizeOrScrollLeavesTheAttachment(code: String) async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        let session = started.session
        let command: CmuxCommand =
            code == "not_owner"
            ? .viewport(Self.first, columns: 50, rows: 30) : .scroll(Self.first, lines: 1, column: 0, row: 0)
        async let outcome = failure { try await session.send(command) }
        _ = try await written(2, to: started.channel)
        await started.channel.emit(refused(2, code))
        #expect(await outcome?.code == CmuxCommandError.Code(rawValue: code))
        let next = input
        async let typed = session.send(next)
        #expect(try await written(3, to: started.channel)[2]["attachment"] == Self.first.id)
        await started.channel.emit(ok(3, Self.first))
        _ = try await typed
    }

    @Test func aCancelledOpenGivesNoStream() async throws {
        let channel = ScriptedCmuxChannel()
        let exec = ScriptedCmuxExec([channel])
        await exec.holdOpens()
        let session = CmuxHostLoopSession(exec: exec)
        let opening = Task { try await session.events() }
        #expect(try await soon { await exec.opening == 1 })
        opening.cancel()
        await exec.releaseOpens()
        await #expect(throws: CancellationError.self) { _ = try await opening.value }
        #expect(await channel.isClosed)
    }

    @Test func theDetachOfALateAttachWaitsItsTurnHoweverLong() async throws {
        let started = try await start(replyLimit: .milliseconds(100))
        try await connect(started)
        try await abandon(.attach(surfaceID: Self.surface), as: 1, of: started)
        await started.channel.holdWrites()
        await started.channel.emit(ok(1, Self.first))
        #expect(try await soon { await started.channel.stalled == 1 })
        try await Task.sleep(for: .milliseconds(250))
        await started.channel.releaseWrites()
        #expect(try await written(2, to: started.channel)[1]["cmd"] == "detach")
    }

    /// Sends a command, lets it reach the Host, and stops waiting for it.
    private func abandon(_ command: CmuxCommand, as number: Int, of started: Started) async throws {
        let sent = sending(command, on: started.session)
        _ = try await written(number, to: started.channel)
        sent.0.cancel()
        #expect(try await soon { sent.1.value == "unknown" })
    }

    @Test func anAttachAnsweredTooLateIsDetached() async throws {
        let started = try await start()
        try await connect(started)
        try await abandon(.attach(surfaceID: Self.surface), as: 1, of: started)
        await started.channel.emit(ok(1, Self.first))
        let commands = try await written(2, to: started.channel)
        #expect(commands[1]["cmd"] == "detach")
        #expect(commands[1]["attachment"] == Self.first.id)
        #expect(await failure { try await started.session.send(input) }?.code == .notAttached)
    }

    @Test func anAttachAnsweredTooLateEndsTheOneItReplaced() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        try await abandon(.attach(surfaceID: Self.surface), as: 2, of: started)
        await started.channel.emit(ok(2, Self.second))
        // `disconnected` would say that cmux was lost, which it was not.
        #expect(try await started.next() == .detached(generation: 1, attachment: Self.first, reason: .closed))
        #expect(try await written(3, to: started.channel)[2]["attachment"] == Self.second.id)
        #expect(await failure { try await started.session.send(input) }?.code == .notAttached)
    }

    @Test(arguments: ["detach", "close", "clear_viewport"])
    func aLateAnswerStillSettlesWhatItReleased(name: String) async throws {
        let ledger = CmuxViewportLedger()
        let started = try await start(viewports: ledger)
        try await connect(started)
        try await attach(started)
        ledger.insert(Self.first)
        let commands: [String: CmuxCommand] = [
            "detach": .detach(Self.first), "close": .closeSurface(Self.first, force: true),
            "clear_viewport": .clearViewport(Self.first),
        ]
        try await abandon(try #require(commands[name]), as: 2, of: started)
        await started.channel.emit(ok(2, Self.first, extra: #","released":true"#))
        #expect(try await soon { ledger.attachments.isEmpty })
        if name != "clear_viewport" {
            #expect(await failure { try await started.session.send(input) }?.code == .notAttached)
        }
    }

    @Test func openingAgainClosesTheEarlierExec() async throws {
        let first = ScriptedCmuxChannel()
        let second = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([first, second]))
        let earlier = try await session.events()
        let later = try await session.events()
        try await eventually("the earlier exec closed") { await first.isClosed }
        #expect(!(await second.isClosed))
        _ = (earlier, later)
    }

    @Test func aSizeLeftByADroppedExecIsClearedOnTheNextConnect() async throws {
        let ledger = CmuxViewportLedger()
        let started = try await start(viewports: ledger)
        try await connect(started)
        try await attach(started)
        let session = started.session
        async let reply = session.send(.viewport(Self.first, columns: 50, rows: 30))
        _ = try await written(2, to: started.channel)
        await started.channel.emit(ok(2, Self.first))
        _ = try await reply
        await started.channel.end()
        #expect(try await started.next() == nil)
        #expect(ledger.attachments == [Self.first])

        let again = try await start(viewports: ledger)
        try await connect(again)
        let commands = try await written(1, to: again.channel)
        #expect(commands[0]["cmd"] == "clear_viewport")
        #expect(commands[0]["surface_id"] == Self.surface)
        #expect(commands[0]["attachment"] == Self.first.id)
        await again.channel.emit(ok(1, Self.first))
        try await eventually("the size forgotten") { ledger.attachments.isEmpty }
    }

    @Test(arguments: ["unknown_delivery", "disconnected", "expired"])
    func aSizeIsKeptUntilItsClearIsKnownToHaveLanded(code: String) async throws {
        let ledger = CmuxViewportLedger()
        ledger.insert(Self.first)
        let started = try await start(viewports: ledger)
        try await connect(started)
        _ = try await written(1, to: started.channel)
        await started.channel.emit(refused(1, code))
        await started.channel.emit(#"{"t":"connected","gen":2,"socket":"/s","now":502}"#)
        _ = try await started.next()
        _ = try await written(2, to: started.channel)
        #expect(ledger.attachments == [Self.first])
        await started.channel.emit(refused(2, "not_found"))
        try await eventually("the size forgotten") { ledger.attachments.isEmpty }
    }

    @Test(arguments: [true, false])
    func aDetachForgetsTheSizeOnlyWhenTheHostReleasedIt(released: Bool) async throws {
        let ledger = CmuxViewportLedger()
        let started = try await start(viewports: ledger)
        try await connect(started)
        try await attach(started)
        ledger.insert(Self.first)
        let session = started.session
        async let reply = session.send(.detach(Self.first))
        _ = try await written(2, to: started.channel)
        await started.channel.emit(ok(2, Self.first, extra: #","released":\#(released)"#))
        _ = try await reply
        #expect(ledger.attachments.isEmpty == released)
    }

    @Test(arguments: ["closed", "revoked"])
    func aSizeCmuxHasDroppedNeedsNoClear(reason: String) async throws {
        let ledger = CmuxViewportLedger()
        let started = try await start(viewports: ledger)
        try await connect(started)
        try await attach(started)
        ledger.insert(Self.first)
        await started.channel.emit(detached(Self.first, reason))
        _ = try await started.next()
        #expect(ledger.attachments.isEmpty)
    }

    @Test func probeSendsImmediatePingAndDetectsLiveOrSilentLinks() async throws {
        let started = try await start(pingInterval: .seconds(60))
        try await connect(started)

        // Live link: probe writes a ping and resolves true as soon as alive arrives.
        let session = started.session
        let probing = Task { await session.probe(timeout: .seconds(2)) }
        try await eventually("probe writes a ping") { await started.channel.pings() >= 1 }
        await started.channel.emit(#"{"t":"alive","now":505}"#)
        #expect(await probing.value == true)

        // Silent link: probe expires false at the requested timeout without hanging for silenceLimit.
        let silent = await session.probe(timeout: .milliseconds(40))
        #expect(silent == false)

        // Closed link: probe returns false immediately.
        await session.stop()
        #expect(await session.probe(timeout: .seconds(2)) == false)
    }

    @Test func probeResolvesImmediatelyWhenInboundBytesStreamMidFrame() async throws {
        let started = try await start(pingInterval: .seconds(60))
        try await connect(started)

        let session = started.session
        let probing = Task { await session.probe(timeout: .seconds(2)) }
        try await eventually("probe writes a ping") { await started.channel.pings() >= 1 }
        // Deliver a partial JSON chunk (no trailing newline yet), as happens mid-download of a large grid frame.
        await started.channel.emitRaw(Data(#"{"t":"grid","partial":"#.utf8))
        #expect(await probing.value == true)
        await session.stop()
    }

    @Test func cacheMissNeedScriptWritesPayloadWithoutCorruptingLatency() async throws {
        let started = try await start(pingInterval: .seconds(60))
        // Bootstrap script written on open is the compact cachedScript (< 2 KB).
        let writtenChunks = await started.channel.written
        #expect(writtenChunks.count == 1)
        #expect(writtenChunks[0].count < 2_000)

        // Simulate host reporting cache miss -> session supplies compressedPayloadLine.
        await started.channel.emit(#"{"t":"need_script","hash":"\#(CmuxHostLoop.programHash)"}"#)
        try await eventually("session writes compressed payload line") {
            await started.channel.written.count >= 2
        }
        let afterMiss = await started.channel.written
        #expect(afterMiss[1] == CmuxHostLoop.compressedPayloadLine)

        // Normal connected + alive proceed cleanly without recording bootstrap upload as ping RTT.
        await started.channel.emit(Self.connected)
        _ = try await started.next()
        await started.channel.emit(#"{"t":"alive","now":501}"#)
        _ = try await started.next()
        #expect(await started.session.currentLatency == nil)
        await started.session.stop()
    }

    enum StreamDropError: String, CaseIterable, Sendable {
        case connectionInvalidated
        case sshChannelFailed
        case transportChannelFailed

        var error: any Error {
            switch self {
            case .connectionInvalidated: SSHError.connectionInvalidated
            case .sshChannelFailed: SSHError.channelFailed
            case .transportChannelFailed: TransportError.channelFailed(detail: "channel closed")
            }
        }
    }

    private func makeLogSpool() -> (AppLogSpool, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "kevin-cmux-loop-logs-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (AppLogSpool(directory: dir, sessionID: String(UUID().uuidString.prefix(8)).lowercased()), dir)
    }

    private func loggedEntries(from spool: AppLogSpool) async throws -> [AppLog.Entry] {
        await spool.flushToDisk()
        let data = await spool.recentTailData()
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .filter { !$0.isEmpty }
        let decoder = JSONDecoder()
        return try lines.map { try decoder.decode(AppLog.Entry.self, from: Data($0.utf8)) }
    }

    @Test(arguments: StreamDropError.allCases)
    func intentionalStopSuppressesReadErrorAndErrorLog(drop: StreamDropError) async throws {
        let (spool, dir) = makeLogSpool()
        defer { try? FileManager.default.removeItem(at: dir) }

        let started = try await start(logSpool: spool)
        try await connect(started)
        try await drained(started.channel)
        await started.channel.failReadsOnClose(with: drop.error)

        await started.session.stop()

        #expect(try await started.next() == nil)
        #expect(try await loggedEntries(from: spool).isEmpty)
    }

    @Test(arguments: StreamDropError.allCases)
    func intentionalReplacementViaEventsSuppressesReadErrorAndErrorLog(drop: StreamDropError) async throws {
        let (spool, dir) = makeLogSpool()
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = ScriptedCmuxChannel()
        let second = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([first, second]), logSpool: spool)

        let earlier = Started(session: session, channel: first, events: try await session.events())
        try await connect(earlier)
        try await drained(first)
        await first.failReadsOnClose(with: drop.error)

        let later = Started(session: session, channel: second, events: try await session.events())
        #expect(try await earlier.next() == nil)
        #expect(await first.isClosed)
        #expect(!(await second.isClosed))

        try await connect(later)
        #expect(try await loggedEntries(from: spool).isEmpty)

        await session.stop()
    }

    @Test(arguments: [false, true])
    func outboundLivenessExpiryStillLogsErrorAndPropagatesFailure(
        closeThrowsInvalidated: Bool
    ) async throws {
        let (spool, dir) = makeLogSpool()
        defer { try? FileManager.default.removeItem(at: dir) }

        let started = try await start(silenceLimit: .seconds(10), logSpool: spool)
        try await connect(started)
        try await drained(started.channel)
        if closeThrowsInvalidated {
            await started.channel.failReadsOnClose(with: SSHError.connectionInvalidated)
        }

        let session = started.session
        let pending = Task { await failure { try await session.send(.createTerminal(workspaceID: nil)) } }
        _ = try await written(1, to: started.channel)

        var caught: (any Error)?
        do {
            while try await started.next() != nil {}
        } catch {
            caught = error
        }
        _ = await pending.value

        if closeThrowsInvalidated {
            #expect(caught as? SSHError == .connectionInvalidated)
        } else {
            #expect(caught as? TransportError == .timedOut)
        }

        let entries = try await loggedEntries(from: spool)
        let errorEntry = try #require(entries.first {
            $0.lvl == .error
                && $0.cat == .cmux
                && $0.msg == "cmux host loop stream ended with error"
        })
        #expect(errorEntry.fields?["outboundExpired"] == "true")
        #expect(errorEntry.fields?["error"]?.isEmpty == false)
    }

    @Test(arguments: StreamDropError.allCases)
    func unintentionalExternalDropPropagatesFailureAndLogsInfoDrop(drop: StreamDropError) async throws {
        let (spool, dir) = makeLogSpool()
        defer { try? FileManager.default.removeItem(at: dir) }

        let started = try await start(logSpool: spool)
        try await connect(started)
        try await drained(started.channel)

        await started.channel.failRead(with: drop.error)

        var caught: (any Error)?
        do {
            while try await started.next() != nil {}
        } catch {
            caught = error
        }

        switch drop {
        case .connectionInvalidated:
            #expect(caught as? SSHError == .connectionInvalidated)
        case .sshChannelFailed:
            #expect(caught as? SSHError == .channelFailed)
        case .transportChannelFailed:
            #expect(caught as? TransportError == .channelFailed(detail: "channel closed"))
        }

        let entries = try await loggedEntries(from: spool)
        #expect(entries.count == 1)
        let dropEntry = try #require(entries.first)
        #expect(dropEntry.lvl == .info)
        #expect(dropEntry.cat == .cmux)
        #expect(dropEntry.msg == "cmux host loop stream dropped (suspension/channel closed)")
        #expect(dropEntry.fields?["error"]?.isEmpty == false)
    }

    @Test func delayedReadCallbackAfterStopAndOwnerReleaseCompletesCleanlyWithoutErrorLog() async throws {
        let (spool, dir) = makeLogSpool()
        defer { try? FileManager.default.removeItem(at: dir) }

        let channel = ScriptedCmuxChannel()
        await channel.leaveReadPendingOnClose()

        var session: CmuxHostLoopSession? = CmuxHostLoopSession(
            exec: ScriptedCmuxExec([channel]), logSpool: spool)
        weak var weakSession = session

        var iterator = try await #require(session).events().makeAsyncIterator()
        await channel.emit(Self.connected)
        #expect(try await iterator.next() == .connected(generation: 1, socket: "/s"))
        try await drained(channel)

        await session?.stop()
        #expect(await channel.isClosed)
        session = nil
        try await eventually("session released") { weakSession == nil }

        await channel.failRead(with: TransportError.sshUnreachable(detail: "Operation canceled"))
        #expect(try await iterator.next() == nil)
        #expect(try await loggedEntries(from: spool).isEmpty)
    }

    @Test func cancelledConsumerStopAndOwnerReleaseWithDelayedReadCallbackSuppressesErrorLog() async throws {
        let (spool, dir) = makeLogSpool()
        defer { try? FileManager.default.removeItem(at: dir) }

        let channel = ScriptedCmuxChannel()
        await channel.leaveReadPendingOnClose()

        var session: CmuxHostLoopSession? = CmuxHostLoopSession(
            exec: ScriptedCmuxExec([channel]), logSpool: spool)
        weak var weakSession = session

        let events = try await #require(session).events()
        let connectedSeen = Outcome()
        let reading = Task {
            for try await event in events {
                if case .connected = event { connectedSeen.record("connected") }
            }
        }
        defer { reading.cancel() }

        await channel.emit(Self.connected)
        try await eventually("consumer saw connected") { connectedSeen.value == "connected" }
        try await drained(channel)

        reading.cancel()
        await session?.stop()
        _ = await reading.result
        try await eventually("stop and lease closed channel") { await channel.closeCount >= 2 }

        session = nil
        try await eventually("session released") { weakSession == nil }

        let closesBeforeFail = await channel.closeCount
        await channel.failRead(with: TransportError.sshUnreachable(detail: "Operation canceled"))
        try await eventually("reader task finished after delayed callback") {
            await channel.closeCount > closesBeforeFail
        }

        #expect(try await loggedEntries(from: spool).isEmpty)
        _ = events
    }

    @Test(arguments: StreamDropError.allCases)
    func cancellingReaderWithoutStopSuppressesReadErrorLog(drop: StreamDropError) async throws {
        let (spool, dir) = makeLogSpool()
        defer { try? FileManager.default.removeItem(at: dir) }

        let channel = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([channel]), logSpool: spool)
        let events = try await session.events()
        let connectedSeen = Outcome()
        let reading = Task {
            for try await event in events {
                if case .connected = event { connectedSeen.record("connected") }
            }
        }
        defer { reading.cancel() }

        await channel.emit(Self.connected)
        try await eventually("consumer saw connected") { connectedSeen.value == "connected" }
        try await drained(channel)
        await channel.failReadsOnClose(with: drop.error)

        reading.cancel()
        _ = await reading.result
        try await eventually("reader task finished after cancellation") {
            await channel.closeCount >= 3
        }

        #expect(try await loggedEntries(from: spool).isEmpty)
        _ = (session, events)
    }

    @Test func disconnectedClearViewportShortCircuitsCleanlyAndPreservesLedger() async throws {
        let (spool, dir) = makeLogSpool()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = CmuxViewportLedger()
        ledger.insert(Self.first)
        let started = try await start(viewports: ledger, logSpool: spool)

        // Disconnected before `.connected`: `.clearViewport` returns cleanly without logging an error
        // and keeps the attachment in `ledger` so `.connected` still cleans it up.
        let reply = try await started.session.send(.clearViewport(Self.first))
        #expect(reply.surfaceID == Self.first.surfaceID)
        #expect(ledger.attachments == [Self.first])
        #expect(try await loggedEntries(from: spool).isEmpty)

        try await connect(started)
        let commands = try await written(1, to: started.channel)
        #expect(commands[0]["cmd"] == "clear_viewport")
        #expect(commands[0]["attachment"] == Self.first.id)
        await started.session.stop()
    }

    @Test(arguments: ["not_found", "stale", "revoked", "invalid"])
    func terminalClearViewportErrorsEvictAttachmentFromLedger(code: String) async throws {
        let ledger = CmuxViewportLedger()
        ledger.insert(Self.first)
        let started = try await start(viewports: ledger)
        try await connect(started)
        _ = try await written(1, to: started.channel)
        await started.channel.emit(refused(1, code))
        try await eventually("terminal error evicts stale clearViewport entry") {
            ledger.attachments.isEmpty
        }
        await started.session.stop()
    }

    @Test func connectedClearViewportReenqueueIsBoundedByPendingLimit() async throws {
        let ledger = CmuxViewportLedger()
        for index in 0..<(CmuxHostLoopSession.pendingLimit + 10) {
            ledger.insert(CmuxAttachment(surfaceID: Self.surface, id: String(format: "%032x", index + 1)))
        }
        let started = try await start(viewports: ledger)
        try await connect(started)
        let pending = await started.session.pendingCount
        #expect(pending == CmuxHostLoopSession.pendingLimit)
        await started.session.stop()
    }

    @Test func outboundLivenessSurvivesSlowSynchronousHostCallPastThreeSeconds() async throws {
        let (spool, dir) = makeLogSpool()
        defer { try? FileManager.default.removeItem(at: dir) }

        let started = try await start(silenceLimit: .seconds(12), logSpool: spool)
        try await connect(started)
        try await drained(started.channel)

        let session = started.session
        let replyTask = Task { try await session.send(.createTerminal(workspaceID: nil)) }
        _ = try await written(1, to: started.channel)

        // Wait 3.5s (longer than the old 3.0s outboundLivenessMin, safely below 7.0s).
        try await Task.sleep(for: .milliseconds(3500))
        await started.channel.emit(ok(1, Self.first))
        _ = try await replyTask.value

        #expect(try await loggedEntries(from: spool).isEmpty)
        await session.stop()
    }

    @Test func probeResolvesEarlyAndCancelsTimeoutCleanly() async throws {
        let started = try await start(pingInterval: .seconds(60))
        try await connect(started)

        let session = started.session
        let probing = Task { await session.probe(timeout: .seconds(60)) }
        try await eventually("probe writes a ping") { await started.channel.pings() >= 1 }
        await started.channel.emit(#"{"t":"alive","now":505}"#)
        #expect(await probing.value == true)
        await session.stop()
    }
}
