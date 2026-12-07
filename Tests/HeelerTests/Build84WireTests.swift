import Foundation
import Testing

@testable import Heeler

@Suite("Compressed probe responses")
struct Build84WireTests {
    @Test func changesFramesCapDecodedBytesAndRejectCorruptGzip() throws {
        let marker = GitProbe.marker(nonce: "ABC")
        let prefix = Data("\n\(marker) status gzip\n".utf8)
        let suffix = Data("\n\(marker) status rc=0\n\n\(marker) done\n".utf8)
        let body = Data(repeating: 0xFF, count: 8_192)
        let frames = GitProbe.Frames(
            stdout: prefix + (try ProjectedGzipCodec.gzip(body)) + suffix,
            stderr: Data(), nonce: "ABC")
        let status = try frames.requiredSection("status", cap: 4_096)
        #expect(status.body == body.prefix(4_096))
        #expect(status.isTruncated)
        let broken = GitProbe.Frames(stdout: prefix + Data([0x1F, 0x8B]) + suffix, stderr: Data(), nonce: "ABC")
        #expect(throws: ChangesReadError.incomplete) { try broken.requiredSection("status", cap: 4_096) }
    }

    @Test func githubDecodesPlainAndCompressedOutputWithTheSameStatusAndError() throws {
        let prefix = Data("\nABC os Linux\n\nABC route exec\n\nABC rc 1\n\nABC ".utf8)
        let body = Data(String(repeating: "abcdefgh", count: 1_024).utf8)
        let suffix = Data("\nABC err\nwarning\nABC done\n".utf8)
        let plain = try #require(GitHubCLIOutcome(stdout: prefix + Data("out\n".utf8) + body + suffix, nonce: "ABC"))
        let compressed = try ProjectedGzipCodec.gzip(body)
        let header = prefix + Data("out-gzip\n".utf8)
        let decoded = try #require(GitHubCLIOutcome(stdout: header + compressed + suffix, nonce: "ABC"))
        #expect(decoded == plain)
        #expect(decoded.run?.output == body)
        #expect(GitHubCLIOutcome(stdout: header + compressed.dropLast(4) + suffix, nonce: "ABC") == nil)
    }
}

@MainActor
@Suite struct CmuxOpeningViewportTests {
    @Test(.timeLimit(.minutes(1))) func aCoalescedOpeningGridPaintsTheViewportBeforeScrollback() async throws {
        let attach = CmuxPaneAttach(surfaceID: "p", write: { _ in }, release: {})
        let session = attach.open(columns: 32, rows: 4)
        let trace = try CmuxOpeningHistoryTrace()
        attach.receive(trace.viewport, sequence: 1)
        attach.receive(trace.deep, sequence: 2)
        attach.receive(trace.latest, sequence: 3)
        var output = session.output.makeAsyncIterator()
        let terminal = CmuxVTModel(columns: 32, rows: 4)
        terminal.feed(try #require(try await output.next()))
        #expect(terminal.history.isEmpty)
        #expect(terminal.screen[0].map(\.text).joined() == "latest")
        terminal.feed(try #require(try await output.next()))
        #expect(terminal.history.map { $0.map(\.text).joined() } == trace.history)
        #expect(terminal.screen[0].map(\.text).joined() == "latest")
        await session.end()
    }

    @Test(.timeLimit(.minutes(1))) func hidingDuringAnAttachGivesBackTheSizeTakenInItsReply() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let attachment = RecordingCmuxTransport.held(pane)
        await link.setReply(CmuxReply(attachment: attachment, viewportApplied: true))
        let gate = ScriptedTransportCallGate()
        let take = CmuxCommand.attachWithViewport(surfaceID: pane, reopen: false, columns: 40, rows: 20, take: true)
        await link.script { command in
            if command == take { await gate.waitUntilOpen() }
        }
        let project = CmuxConsoleProjection(host: Host(address: "mac", username: "dev", serverKind: .cmux),
                                            connect: { link }, onChange: {})
        defer { project.end() }
        project.start(isActive: true)
        link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture"))
        let inventory = #"{"t":"inventory","gen":1,"attach_viewport":true,"groups":[],"workspaces":[{"id":"w","title":"work","terminals":[{"id":"\#(pane)","title":"shell","is_ready":true}]}]}"#
        link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(inventory.utf8))))
        while project.status != .connected || project.terminalsByPane[pane] == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let store = AttachTerminalStore(target: .terminal(pane), runTerminal: project.terminalRunner())
        store.viewDidResize(cols: 40, rows: 20)
        await gate.waitForEntry()
        store.setViewed(false)
        await gate.open()
        while !(await link.commands.contains { $0.1 == .clearViewport(attachment) }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await link.commands.map(\.1) == [take, .clearViewport(attachment)])
        await store.stop()
    }
}
