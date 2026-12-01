import Foundation
import Testing

@testable import Heeler

@MainActor
struct CmuxChatProjectionTests {
    @MainActor private struct Fixture {
        let host = Host(address: "test-mac", username: "dev", serverKind: .cmux)
        let pane = UUID().uuidString
        let link = RecordingCmuxTransport()

        func inventory(_ generation: Int = 1) throws {
            try emit(#"{"t":"connected","gen":\#(generation),"socket":"fixture.sock"}"#)
            try emit(#"{"t":"inventory","gen":\#(generation),"workspaces":[{"id":"\#(UUID().uuidString)","title":"Build","terminals":[{"id":"\#(pane)","agent_source":"omp","agent_state":"blocked","tty":"ttys013","foreground_pid":42,"current_directory":"/work"}]}],"groups":[]}"#)
        }

        func emit(_ json: String) throws {
            link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(json.utf8))))
        }

        func grid() throws {
            try emit(#"{"t":"grid","gen":1,"surface_id":"\#(pane)","grid":{"format":"cmux.render-grid.v1","columns":80,"rows":24,"modes":[{"code":2004,"on":true}],"row_spans":[]}}"#)
        }

        func connect(deadline: Duration = .seconds(2)) async throws -> CmuxConsoleProjection {
            let projection = CmuxConsoleProjection(host: host, connect: { [link] in link }, chatDeadline: deadline, onChange: {})
            projection.start(isActive: true)
            try inventory()
            while projection.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
            return projection
        }

        func seed(start: String) async {
            await link.files.setProcessEnvironment(["CMUX_SURFACE_ID": pane], forProcess: 42, name: "omp", start: start)
        }
    }

    @Test(.timeLimit(.minutes(1))) func chatSharesOneWriterAndRereadsTheProcessAfterAcknowledgedPaste() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        let cards = try #require(p.checkedChatTyping(at: f.pane) as? CmuxChatTyping)
        let send = p.checkedComposerSend(for: f.pane, keepingTo: TerminalCorePin(joined: p.inventoryCore), live: { p })
        #expect(cards === (send as? CmuxComposerSend)?.typing)
        let lease = try await p.openChat(f.pane)
        try f.grid()
        let first = try await lease.read()
        #expect(first.holder.pid == 42 && first.bracketedPaste)
        #expect(!first.blocked)
        try await lease.write(.paste("one\ntwo"))
        await f.seed(start: "two")
        let second = try await lease.read()
        #expect(second.holder.connectionID == first.holder.connectionID)
        #expect(second.holder.start != first.holder.start)
        let samples = await f.link.files.processReadRequests
        #expect(samples.count >= 2)
        #expect(samples.allSatisfy { $0.darwinForegroundTTY == "ttys013" })
        try await lease.settle()
        #expect(await f.link.commands.map(\.1) == [.attach(surfaceID: f.pane),
                                                   .input(surfaceID: f.pane, text: "one\ntwo", paste: true),
                                                   .attach(surfaceID: f.pane)])
        await lease.close()
        let state = p.chatInputStates[f.pane]
        try f.inventory(2)
        while p.generation != 2 || p.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        #expect(cards !== (p.checkedChatTyping(at: f.pane) as? CmuxChatTyping))
        #expect(state === p.chatInputStates[f.pane])
        #expect(await send?.send("stale", route: .terminal, attach: nil) == .failed(CmuxFailure.notConnected.localizedDescription))
    }

    @Test(.timeLimit(.minutes(1))) func aStalledReadOrWriteEndsAndOnlyDefiniteRefusalsAreSafeToRetry() async throws {
        let f = Fixture()
        let p = try await f.connect(deadline: .milliseconds(120))
        defer { p.end() }
        let lease = try await p.openChat(f.pane)
        await #expect(throws: AsyncDeadlineError.timedOut) { try await lease.read() }
        await f.link.script { _ in try await Task.sleep(for: .seconds(3)) }
        await #expect(throws: AsyncDeadlineError.timedOut) { try await lease.write(.paste("typed once")) }
        await #expect(throws: AsyncDeadlineError.timedOut) { try await lease.settle() }
        await f.link.script(nil)
        await f.link.setReply(CmuxReply(queued: true))
        await #expect(throws: CmuxFailure.deliveryUnknown) { try await lease.write(.paste("queued")) }
        await f.link.script { _ in throw CmuxFailure.notConnected }
        await #expect(throws: TerminalAttachInputError.sessionEnded) { try await lease.write(.keys(["enter"])) }
        await f.link.script(nil)
        await lease.close()
        await f.link.script { _ in try await Task.sleep(for: .seconds(3)) }
        await #expect(throws: AsyncDeadlineError.timedOut) { try await p.openChat(f.pane) }
    }

    @Test(.timeLimit(.minutes(1))) func consoleChecksTheBoundSessionBeforeChatCanWrite() async throws {
        let f = Fixture()
        let console = ConsoleStore(prefetchesProcessBoundChats: false, connectCmux: { _, _ in f.link })
        console.setHosts([f.host])
        try f.inventory()
        await console.reactivate()
        defer { console.setHosts([]) }
        while console.agents.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let agent = try #require(console.agents.first)
        let chat = try #require(console.chatStore(for: agent, program: .omp))
        let check = try #require(chat.composerSessionInputCheck)
        #expect(await !check())
    }
}
