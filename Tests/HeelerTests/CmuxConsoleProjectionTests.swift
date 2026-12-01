import Foundation
import Testing

@testable import Heeler

@MainActor
struct CmuxConsoleProjectionTests {
    @Test func onlyListedTerminalSurfacesBecomeRowsAndKeepTheirIDWhenMoved() throws {
        let work = UUID().uuidString
        let other = UUID().uuidString
        let ids = (0..<22).map { _ in UUID().uuidString }
        let terminals: [[String: Any]] = ids.enumerated().map { index, id in
            var terminal: [String: Any] = ["id": id, "title": "Terminal \(index)", "current_directory": "/work/\(index)",
                                           "is_focused": false, "is_ready": true]
            if index == 2 { terminal["agent_source"] = "claude_code"; terminal["agent_state"] = "Running" }
            return terminal
        }
        func rows(_ workID: String, name: String) throws -> ConsolePaneRowBuilder {
            let json: [String: Any] = [
                "groups": [],
                "workspaces": [["id": workID, "window_id": UUID().uuidString, "title": name,
                                "current_directory": "/work", "is_selected": false, "is_pinned": false,
                                "unread_count": 0, "has_unread": false, "terminals": terminals,
                                "surfaces": [["kind": "browser", "surface_id": UUID().uuidString]]]],
                "workers": [["id": UUID().uuidString, "title": "headless worker", "agent_source": "codex"]]
            ]
            let data = try JSONSerialization.data(withJSONObject: json)
            let inventory = try JSONDecoder().decode(CmuxInventory.self, from: data)
            return ConsolePaneRowBuilder(host: Host(address: "mac", username: "dev", serverKind: .cmux),
                                         inventory: CmuxOrganization.snapshot(inventory))
        }
        for (workspace, name) in [(work, "Build"), (other, "Review")] {
            let builder = try rows(workspace, name: name)
            let agents = builder.agentRows(liveChange: { _ in nil })
            let panes = builder.terminalRows(agents: agents, liveChange: { _ in nil })
            #expect(Set(panes.keys) == Set(ids))
            #expect(Set(agents.keys) == [ids[2]])
            #expect(agents[ids[2]]?.workspaceLabel == name)
            #expect(panes[ids[2]]?.pane.cwd == "/work/2")
            #expect(panes[ids[2]]?.displayTitle == "Terminal 2")
            #expect(panes[ids[2]]?.workspaceID == workspace)
        }
    }
}

private actor RecordingCmuxTransport: CmuxTransport {
    nonisolated let routeID: UUID? = nil
    nonisolated let files = ScriptedTmuxHost()
    nonisolated var hostHelperHost: any HostHelperHost { files }
    nonisolated var hostServices: any HostServices { files }
    let isConnected = true
    nonisolated let eventsPipe = AsyncThrowingStream<CmuxEvent, any Error>.makeStream()
    private(set) var commands: [(Int?, CmuxCommand)] = []
    func status() throws -> CmuxStatus { throw CmuxFailure.notConnected }
    func events() -> AsyncThrowingStream<CmuxEvent, any Error> { eventsPipe.stream }
    func send(_ command: CmuxCommand, generation: Int?) -> CmuxReply {
        commands.append((generation, command))
        return CmuxReply()
    }
    func close() { eventsPipe.continuation.finish() }
    func abandon() { close() }
}

extension CmuxConsoleProjectionTests {
    @Test(.timeLimit(.minutes(1))) func aRestartInvalidatesEveryOldWriterEvenWhenTheUUIDShowsUpAgain() async throws {
        let link = RecordingCmuxTransport()
        let host = Host(address: "mac", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(host: host, connect: { link }, onChange: {})
        defer { project.end() }
        func emit(_ json: String) throws {
            link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(json.utf8))))
        }
        let pane = UUID().uuidString
        let workspace = UUID().uuidString
        func list(generation: Int) async throws {
            try emit(#"{"t":"connected","gen":\#(generation),"socket":"test.sock"}"#)
            try emit(#"{"t":"inventory","gen":\#(generation),"groups":[],"workspaces":[{"id":"\#(workspace)","title":"work","terminals":[{"id":"\#(pane)","title":"shell","is_ready":true}]}]}"#)
            while project.generation != generation || project.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        }
        project.start(isActive: true)
        try await list(generation: 1)
        #expect(await link.commands.isEmpty)
        let reader = UUID()
        let old = try await project.openSurface(pane, user: reader)
        #expect(await link.commands.map(\.1) == [.attach(surfaceID: pane)])
        try emit(#"{"t":"unavailable","reason":"not_running"}"#)
        while !project.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        await #expect(throws: CmuxFailure.notConnected) { try await project.closePane(pane) }
        #expect(throws: CmuxFailure.notConnected) { try project.require(old, user: reader) }
        try await list(generation: 2)
        #expect(throws: CmuxFailure.notConnected) { try project.require(old, user: reader) }
        await project.release(old, user: reader)
        #expect(await link.commands.map(\.1) == [.attach(surfaceID: pane)])
        try await project.closePane(pane)
        #expect(await link.commands.last?.0 == 2)
        #expect(await link.commands.last?.1 == .closeSurface(surfaceID: pane, force: true))
    }
}
