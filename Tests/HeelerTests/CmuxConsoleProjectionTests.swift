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
            if index == 3 { terminal["foreground_executable"] = "/Users/dev/bin/omp" }
            if index == 4 { terminal["foreground_executable"] = "/opt/bin/agy" }
            if index == 5 { terminal["foreground_executable"] = "/usr/local/bin/swarm" }
            if index == 6 { terminal["foreground_executable"] = "/bin/zsh" }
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
            #expect(Set(agents.keys) == [ids[2], ids[3], ids[4]])
            #expect(agents[ids[2]]?.workspaceLabel == name)
            #expect(panes[ids[2]]?.pane.cwd == "/work/2")
            #expect(panes[ids[2]]?.displayTitle == "Terminal 2")
            #expect(panes[ids[2]]?.workspaceID == workspace)
        }
    }
}

actor RecordingCmuxTransport: CmuxTransport {
    nonisolated let routeID: UUID? = nil
    nonisolated let files = ScriptedTmuxHost()
    nonisolated var hostHelperHost: any HostHelperHost { files }
    nonisolated var hostServices: any HostServices { files }
    let isConnected = true
    nonisolated let eventsPipe = AsyncThrowingStream<CmuxEvent, any Error>.makeStream()
    var beforeReply: (@Sendable (CmuxCommand) async throws -> Void)?
    func script(_ operation: (@Sendable (CmuxCommand) async throws -> Void)?) { beforeReply = operation }
    var reply = CmuxReply()
    func setReply(_ reply: CmuxReply) { self.reply = reply }
    private(set) var commands: [(Int?, CmuxCommand)] = []
    func status() throws -> CmuxStatus { throw CmuxFailure.notConnected }
    func events() -> AsyncThrowingStream<CmuxEvent, any Error> { eventsPipe.stream }
    func send(_ command: CmuxCommand, generation: Int?) async throws -> CmuxReply {
        commands.append((generation, command))
        try await beforeReply?(command)
        var answer = reply
        switch command {
        case .attach(let surface, _): answer.attachment = Self.held(surface)
        case .settle: answer.gridSequence = screens + 1
        default: return answer
        }
        if let screen {
            screens += 1
            if let event = screen(screens) { eventsPipe.continuation.yield(event) }
        }
        return answer
    }
    /// What the loop sends after an attach or a settle, under the number given.
    private var screen: (@Sendable (Int) -> CmuxEvent?)?
    private var screens = 0
    var nextScreen: Int { screens + 1 }
    func paint(_ screen: (@Sendable (Int) -> CmuxEvent?)?) { self.screen = screen }
    /// The attachment every attach of `surface` answers with.
    static func held(_ surface: String) -> CmuxAttachment {
        CmuxAttachment(surfaceID: surface, id: "held")
    }
    func close() { eventsPipe.continuation.finish() }
    func abandon() { close() }
}

extension CmuxConsoleProjectionTests {
    @Test(.timeLimit(.minutes(1))) func aSocketModeRefusalStopsTheHostLoopUntilRetry() async throws {
        let link = RecordingCmuxTransport()
        let project = CmuxConsoleProjection(host: Host(address: "mac", username: "dev", serverKind: .cmux),
                                            connect: { link }, onChange: {})
        defer { project.end() }
        project.start(isActive: true)
        link.eventsPipe.continuation.yield(.unavailable(.init(reason: .refused, detail: "")))
        while project.status != .failed(.cmuxAccessRefused) || project.transport != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await link.commands.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func foregroundingDuringADialKeepsThatConnection() async throws {
        let link = RecordingCmuxTransport()
        let project = CmuxConsoleProjection(host: Host(address: "mac", username: "dev", serverKind: .cmux),
                                            connect: { link }, onChange: {})
        defer { project.end() }
        project.start(isActive: true)
        await project.revalidate()
        for event in [#"{"t":"connected","gen":1,"socket":"test.sock"}"#,
                      #"{"t":"inventory","gen":1,"groups":[],"workspaces":[]}"#] {
            link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(event.utf8))))
        }
        while project.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        #expect(project.status == .connected)
    }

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
        let firstInstance = try #require(project.inventoryCore)
        let pin = TerminalCorePin(joined: firstInstance)
        let reader = UUID()
        let old = try await project.openSurface(pane, user: reader)
        #expect(await link.commands.map(\.1) == [.attach(surfaceID: pane)])
        try emit(#"{"t":"unavailable","reason":"not_running"}"#)
        while !project.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        await #expect(throws: CmuxFailure.notConnected) { try await project.closePane(pane) }
        #expect(throws: CmuxFailure.notConnected) { try project.require(old, user: reader) }
        try await list(generation: 2)
        let handler = TerminalSessionHandler { _ in Issue.record("A retired terminal detail reopened") }.keeping(to: pin)
        let request = TerminalAttachRequest(target: .terminal(pane), cols: 80, rows: 24)
        await #expect(throws: TerminalProgramEnd.finished) { try await project.terminalRunner()(request, handler) }
        #expect(throws: CmuxFailure.notConnected) { try project.require(old, user: reader) }
        await project.release(old, user: reader)
        #expect(await link.commands.map(\.1) == [.attach(surfaceID: pane)])
        try await project.closePane(pane)
        let held = RecordingCmuxTransport.held(pane)
        #expect(await link.commands.dropFirst().map(\.0) == [2, 2, 2])
        #expect(await link.commands.dropFirst().map(\.1)
            == [.attach(surfaceID: pane), .closeSurface(held, force: true), .detach(held)])
    }
}


extension CmuxConsoleProjectionTests {
    @Test(.timeLimit(.minutes(1))) func launchingUsesOneCreateWithTheRequestedDirectoryAndProgram() async throws {
        let link = RecordingCmuxTransport()
        let host = Host(address: "mac", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(host: host, connect: { link }, onChange: {})
        defer { project.end() }
        let workspace = UUID().uuidString
        let pane = UUID().uuidString
        let events = [
            #"{"t":"connected","gen":8,"socket":"test.sock"}"#,
            #"{"t":"inventory","gen":8,"groups":[],"workspaces":[{"id":"\#(workspace)","title":"work","terminals":[]}]}"#
        ]
        for event in events {
            link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(event.utf8))))
        }
        project.start(isActive: true)
        while project.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        await link.setReply(CmuxReply(surfaceID: pane, workspaceID: workspace))
        let cwd = "/work/with spaces"
        let shell = try await project.createShellTerminal(.init(workspaceID: workspace, cwd: cwd))
        #expect(shell.paneID == pane)
        let request = AgentLaunchRequest(kind: "omp", name: "build", arguments: ["--profile", "two words"],
                                         workspaceID: workspace, cwd: cwd, environment: ["TEAM": "dev"])
        let agent = try await project.startAgent(request)
        #expect(agent.paneID == pane)
        let sent = await link.commands
        #expect(sent.map(\.0) == [8, 8])
        #expect(sent.first?.1 == .createTerminal(workspaceID: workspace, cwd: cwd, argv: [], environment: [:]))
        guard case .createTerminal(let target, let directory, let argv, let environment) = sent.last?.1 else {
            Issue.record("Expected one atomic create for the agent")
            return
        }
        #expect(target == workspace && directory == cwd)
        #expect(argv == ["omp", "--profile", "two words"])
        #expect(environment["TEAM"] == "dev")
    }
}

extension CmuxConsoleProjectionTests {
    private func listed(_ link: RecordingCmuxTransport, pane: String) async throws -> CmuxConsoleProjection {
        let project = CmuxConsoleProjection(host: Host(address: "mac", username: "dev", serverKind: .cmux),
                                            connect: { link }, onChange: {})
        project.start(isActive: true)
        for event in [#"{"t":"connected","gen":1,"socket":"test.sock"}"#,
                      #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(UUID().uuidString)","title":"work","terminals":[{"id":"\#(pane)","title":"shell","is_ready":true}]}]}"#] {
            link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(event.utf8))))
        }
        while project.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        return project
    }

    private func revoke(_ attachment: String, of pane: String, on link: RecordingCmuxTransport) throws {
        let line = #"{"t":"detached","gen":1,"surface_id":"\#(pane)","attachment":"\#(attachment)","reason":"revoked"}"#
        link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(line.utf8))))
    }

    @Test(.timeLimit(.minutes(1))) func aDisconnectFromTheMacEndsTheAttachAndOnlyAUsersOpenUndoesIt() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let viewer = UUID()
        let surface = try await project.openSurface(pane, user: viewer, reopen: true)
        #expect(await link.commands.map(\.1) == [.attach(surfaceID: pane)])
        try revoke("an earlier one", of: pane, on: link)
        try revoke("held", of: pane, on: link)
        while (try? project.require(surface, user: viewer)) != nil { try await Task.sleep(for: .milliseconds(5)) }
        let reader = UUID()
        let again = try await project.openSurface(pane, user: reader)
        #expect(await link.commands.last?.1 == .attach(surfaceID: pane))
        try revoke("held", of: pane, on: link)
        while (try? project.require(again, user: reader)) != nil { try await Task.sleep(for: .milliseconds(5)) }
        _ = try await project.openSurface(pane, user: UUID(), reopen: true)
        #expect(await link.commands.last?.1 == .attach(surfaceID: pane, reopen: true))
    }

    @Test(.timeLimit(.minutes(1))) func anAttachTheHostRefusesAsRevokedSaysSoAndTheNextUsersOpenReopens() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        await link.script { command in
            if case .attach(_, false) = command {
                throw CmuxFailure.command(.init(code: .revoked, message: "disconnected on the Mac"))
            }
        }
        await #expect(throws: CmuxConsoleProjection.disconnectedOnTheMac) {
            try await project.openSurface(pane, user: UUID(), reopen: true)
        }
        _ = try await project.openSurface(pane, user: UUID(), reopen: true)
        #expect(await link.commands.map(\.1) == [.attach(surfaceID: pane), .attach(surfaceID: pane, reopen: true)])
    }

    /// A screen that comes back builds a new terminal store without the user.
    @Test(.timeLimit(.minutes(1))) func openingATerminalAgainDoesNotUndoADisconnectButReattachDoes() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        await link.script { command in
            if case .attach(_, false) = command {
                throw CmuxFailure.command(.init(code: .revoked, message: "disconnected on the Mac"))
            }
        }
        let handler = TerminalSessionHandler { session in await session.end() }
        func open(askingAgain: Bool) async throws {
            var request = TerminalAttachRequest(target: .terminal(pane), cols: 80, rows: 24)
            request.userAskedAgain = askingAgain
            try await project.terminalRunner()(request, handler)
        }
        for _ in 0..<2 {
            await #expect(throws: CmuxConsoleProjection.disconnectedOnTheMac) { try await open(askingAgain: false) }
        }
        try await open(askingAgain: true)
        let attaches = await link.commands.map(\.1).filter { if case .attach = $0 { true } else { false } }
        #expect(attaches == [.attach(surfaceID: pane), .attach(surfaceID: pane),
                             .attach(surfaceID: pane, reopen: true)])
    }

    @Test(.timeLimit(.minutes(1))) func onlyAReattachSaysTheUserAskedAgain() async throws {
        @MainActor final class Asked { var values: [Bool] = [] }
        let asked = Asked()
        let store = AttachTerminalStore(target: "pane") { request, _ in
            await MainActor.run { asked.values.append(request.userAskedAgain) }
            throw TransportError.hostFeatureUnavailable(feature: "refused")
        }
        func ended(after attempts: Int) async throws {
            while true {
                if asked.values.count == attempts, case .ended = store.status { return }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        store.viewDidResize(cols: 80, rows: 24)
        try await ended(after: 1)
        store.retry()
        try await ended(after: 2)
        #expect(asked.values == [false, true])
        await store.stop()
    }

    @Test func eachHostKeepsOneClientNameAcrossLaunches() throws {
        let suite = "cmux-client-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = UUID()
        let phone = UUID()
        func client(_ host: Host.ID, on device: UUID) -> String {
            CmuxViewportLedger.persisted(for: host, in: defaults, device: device).client
        }
        let name = client(first, on: phone)
        #expect(client(first, on: phone) == name)
        #expect(client(UUID(), on: phone) != name)
        // A backup restored on another device brings the stored names with it.
        #expect(client(first, on: UUID()) != name)
        #expect(name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
    }
}
