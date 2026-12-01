import Foundation
import Testing

@testable import Heeler

/// A host loop exec the test writes the output of.
actor ScriptedCmuxChannel: WindowsTerminalExecChannel {
    private(set) var written: [Data] = []
    private(set) var isClosed = false
    private var failsWrites = false
    private var pending: [Data] = []
    private var ended = false
    private var reader: CheckedContinuation<Data?, any Error>?
    private var silence: Task<Void, Never>?

    func write(_ data: Data, timeout: Duration) async throws {
        if isClosed || failsWrites { throw TransportError.sshUnreachable(detail: "closed") }
        written.append(data)
    }

    func read(maximumBytes: Int, timeout: Duration) async throws -> Data? {
        if !pending.isEmpty { return pending.removeFirst() }
        if ended || isClosed { return nil }
        return try await withCheckedThrowingContinuation { continuation in
            reader = continuation
            silence = Task {
                guard (try? await Task.sleep(for: timeout)) != nil else { return }
                expire()
            }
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
        isClosed = true
        deliver(nil)
    }

    func emit(_ line: String) {
        let data = Data((line + "\n").utf8)
        if reader == nil {
            pending.append(data)
        } else {
            deliver(data)
        }
    }

    func end() {
        ended = true
        deliver(nil)
    }

    func failWrites() { failsWrites = true }

    /// The commands written after the script, without pings.
    func commands() -> [[String: String]] {
        written.dropFirst().compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                object["cmd"] as? String != "ping"
            else { return nil }
            return object.mapValues { "\($0)" }
        }
    }

    func pings() -> Int {
        written.filter { $0 == CmuxCommand.ping }.count
    }
}

actor ScriptedCmuxExec: CmuxHostExec {
    private var channels: [ScriptedCmuxChannel]
    private(set) var opened = 0

    init(_ channels: [ScriptedCmuxChannel]) {
        self.channels = channels
    }

    func runCmuxProbe(_ script: Data) async throws -> GitExecResult {
        GitExecResult(stdout: Data(), stderr: Data(), exitStatus: 0)
    }

    func openCmuxHostLoop(_ script: Data) async throws -> any WindowsTerminalExecChannel {
        guard !channels.isEmpty else { throw TransportError.sshUnreachable(detail: "no channel") }
        opened += 1
        let channel = channels.removeFirst()
        try await channel.write(script, timeout: .seconds(1))
        return channel
    }
}

@Suite(.timeLimit(.minutes(1))) struct CmuxHostLoopSessionTests {
    private static let surface = CmuxWireVectors.surface
    private static let connected = #"{"t":"connected","gen":1,"socket":"/s"}"#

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
        pingInterval: Duration = .seconds(60),
        silenceLimit: Duration = .seconds(30),
        replyLimit: Duration = .seconds(30)
    ) async throws -> Started {
        let session = CmuxHostLoopSession(
            exec: ScriptedCmuxExec([channel]), pingInterval: pingInterval, silenceLimit: silenceLimit,
            replyLimit: replyLimit)
        return Started(session: session, channel: channel, events: try await session.events())
    }

    private func connect(_ started: Started) async throws {
        await started.channel.emit(Self.connected)
        #expect(try await started.next() == .connected(generation: 1, socket: "/s"))
    }

    private func written(_ count: Int, to channel: ScriptedCmuxChannel) async throws -> [[String: String]] {
        while await channel.commands().count < count {
            try await Task.sleep(for: .milliseconds(5))
        }
        return await channel.commands()
    }

    private func attach(_ started: Started, id: Int = 1) async throws {
        let session = started.session
        async let reply = session.send(.attach(surfaceID: Self.surface))
        _ = try await written(id, to: started.channel)
        await started.channel.emit(#"{"t":"result","id":\#(id),"ok":true,"surface_id":"\#(Self.surface)"}"#)
        _ = try await reply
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
        .input(surfaceID: Self.surface, text: "ls\r", paste: false)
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
        await started.channel.emit(#"{"t":"connected","gen":2,"socket":"/s"}"#)
        _ = try await started.next()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await started.channel.commands().isEmpty)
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
        await started.channel.emit(#"{"t":"result","id":2,"ok":true,"queued":true}"#)
        #expect(try await reply.queued)
    }

    @Test func anErrorReplyThrowsIt() async throws {
        let started = try await start()
        try await connect(started)
        let session = started.session
        async let outcome = failure { try await session.send(.attach(surfaceID: Self.surface)) }
        _ = try await written(1, to: started.channel)
        await started.channel.emit(#"{"t":"result","id":1,"ok":false,"error":{"code":"not_found","message":"gone"}}"#)
        #expect(await outcome == .command(CmuxCommandError(code: .notFound, message: "gone")))
        #expect(await failure { try await started.session.send(input) }?.code == .notAttached)
    }

    @Test func aWriteTheHostCannotConfirmReadsAsUnknownNotAsRefused() async throws {
        let started = try await start()
        try await connect(started)
        let session = started.session
        async let outcome = failure { try await session.send(.createTerminal(workspaceID: nil)) }
        _ = try await written(1, to: started.channel)
        await started.channel.emit(
            #"{"t":"result","id":1,"ok":false,"error":{"code":"unknown_delivery","message":"no answer"}}"#)
        #expect(await outcome == .deliveryUnknown)
    }

    @Test func aSizeIsForgottenOnlyOnceItsClearIsKnownToHaveLanded() async throws {
        let ledger = CmuxViewportLedger()
        ledger.insert(Self.surface)
        let channel = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([channel]), viewports: ledger)
        let started = Started(session: session, channel: channel, events: try await session.events())
        try await connect(started)
        _ = try await written(1, to: channel)
        await channel.emit(
            #"{"t":"result","id":1,"ok":false,"error":{"code":"unknown_delivery","message":"no answer"}}"#)
        await channel.emit(#"{"t":"alive"}"#)
        await channel.emit(#"{"t":"connected","gen":2,"socket":"/s"}"#)
        _ = try await started.next()
        _ = try await written(2, to: channel)
        #expect(ledger.surfaces == [Self.surface])
        await channel.emit(#"{"t":"result","id":2,"ok":false,"error":{"code":"not_found","message":"gone"}}"#)
        while !ledger.surfaces.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aDetachedTerminalReceivesNothingMore() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        await started.channel.emit(
            #"{"t":"detached","gen":1,"surface_id":"\#(Self.surface)","reason":"closed"}"#)
        _ = try await started.next()
        for command in [input, .key(surfaceID: Self.surface, .enter)] {
            #expect(await failure { try await started.session.send(command) }?.code == .notAttached)
        }
        #expect(await started.channel.commands().count == 1)
    }

    @Test func aCommandForAnEarlierConnectionIsRefused() async throws {
        let started = try await start()
        try await connect(started)
        try await attach(started)
        await started.channel.emit(#"{"t":"connected","gen":2,"socket":"/s"}"#)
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
        let started = try await start(replyLimit: .milliseconds(500))
        try await connect(started)
        try await attach(started)
        let session = started.session
        var sends: [Task<Void, Never>] = []
        for index in 0..<20 {
            sends.append(
                Task {
                    _ = try? await session.send(.input(surfaceID: Self.surface, text: "\(index)", paste: false))
                })
            _ = try await written(index + 2, to: started.channel)
        }
        let texts = await started.channel.commands().dropFirst().compactMap { $0["text"] }
        #expect(texts == (0..<20).map(String.init))
        for send in sends { send.cancel() }
    }

    @Test func pingsKeepTheLoopAliveOnceItHasSpoken() async throws {
        let started = try await start(pingInterval: .milliseconds(20))
        try await Task.sleep(for: .milliseconds(80))
        #expect(await started.channel.written.count == 1)
        try await connect(started)
        while await started.channel.pings() < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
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
        while !(await channel.isClosed) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await failure { try await session.send(input) } == .notConnected)
    }

    @Test func openingAgainClosesTheEarlierExec() async throws {
        let first = ScriptedCmuxChannel()
        let second = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([first, second]))
        let earlier = try await session.events()
        let later = try await session.events()
        while !(await first.isClosed) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!(await second.isClosed))
        _ = (earlier, later)
    }

    @Test func aViewportLeftByADroppedExecIsClearedOnTheNextConnect() async throws {
        let ledger = CmuxViewportLedger()
        let first = ScriptedCmuxChannel()
        let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([first]), viewports: ledger)
        let started = Started(session: session, channel: first, events: try await session.events())
        try await connect(started)
        try await attach(started)
        async let reply = session.send(.viewport(surfaceID: Self.surface, columns: 50, rows: 30))
        _ = try await written(2, to: first)
        await first.emit(#"{"t":"result","id":2,"ok":true}"#)
        _ = try await reply
        await first.end()
        #expect(try await started.next() == nil)

        let second = ScriptedCmuxChannel()
        let next = CmuxHostLoopSession(exec: ScriptedCmuxExec([second]), viewports: ledger)
        let again = Started(session: next, channel: second, events: try await next.events())
        try await connect(again)
        let commands = try await written(1, to: second)
        #expect(commands[0]["cmd"] == "clear_viewport")
        #expect(commands[0]["surface_id"] == Self.surface)
        await second.emit(#"{"t":"result","id":1,"ok":true}"#)
        while !ledger.surfaces.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
