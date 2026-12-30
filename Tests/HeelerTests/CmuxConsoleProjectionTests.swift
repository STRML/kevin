import Darwin
import Foundation
import Network
import Observation
import SwiftUI
import XCTest
import Synchronization
import Testing

@testable import Heeler

@MainActor
struct CmuxConsoleProjectionTests {
    @Test(.timeLimit(.minutes(1))) func build51HelperFileShowsOnlyTheUserPromptInAgents() async throws {
        let fixture = try #require(CmuxWireVectors.root()["build51AgyPreviews"] as? [String: Any])
        // The host-loop test reads the released helper's complete file and checks these inventory fields.
        let wire = try #require(fixture["inventory"] as? [String: Any])
        let inventory = try JSONDecoder().decode(CmuxInventory.self, from: JSONSerialization.data(withJSONObject: wire))
        let host = Host(address: "MacBook", username: "dev", serverKind: .cmux)
        let link = RecordingCmuxTransport()
        let projection = CmuxConsoleProjection(host: host, connect: { link }, onChange: {})
        let store = ConsoleStore(makeProjection: { _ in projection })
        store.setHosts([host])
        defer {
            store.setHosts([])
            projection.end()
        }
        projection.start(isActive: true)
        try await reconnect(link, projection, generation: 1, inventory: inventory)
        let short = try #require(projection.agentsByPane["11111111-1111-4111-8111-111111111111"])
        let clipped = try #require(projection.agentsByPane["22222222-2222-4222-8222-222222222222"])
        #expect(store.listMessageMember(for: short)?.message?.displayText == "You: Yes build it all")
        let originalWords = "Yes build it all " + String(repeating: "x", count: 203)
        #expect(store.listMessageMember(for: clipped)?.message?.displayText == "You: " + originalWords + "…")
    }

    @Test func oldHostHelperClipsInsideTheClosingDelimiter() throws {
        let cases = try #require(CmuxWireVectors.root()["legacyAgyPreviewCuts"] as? [[String: Any]])
        for row in cases {
            let body = String(repeating: "x", count: try #require(row["bodyCount"] as? Int))
            let suffix = try #require(row["suffix"] as? String)
            let raw = "<USER_REQUEST> " + body + suffix
            let wire = try JSONSerialization.data(withJSONObject: ["k": "prompt", "at": 12, "text": raw] as [String: Any])
            let summary = try JSONDecoder().decode(CmuxAgentSummary.self, from: wire)
            #expect(summary.listPreview(for: "agy")?.displayText == "You: " + body + "…")
            #expect(AgyStep.userRequest(in: raw, truncated: true)?.text == body + suffix)
        }
    }

    @Test func wrappedPromptsUseTheSameWordsInChatAndListPreviews() throws {
        let cases = try #require(CmuxWireVectors.root()["agyPromptPreviews"] as? [[String: String]])
        for row in cases {
            let raw = try #require(row["raw"])
            let expected = try #require(row["text"])
            #expect(AgyStep.userRequest(in: raw, truncated: false)?.text == expected)
            let oldLine = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let payload: [String: Any] = ["k": "prompt", "at": 123, "text": oldLine]
            let message = try JSONDecoder().decode(CmuxAgentSummary.self, from: JSONSerialization.data(withJSONObject: payload))
            let member = AgentListMessageMember(cell: AgentListMessageCell(message.listPreview(for: "agy")),
                                                status: .working, name: "Canvas")
            #expect(member.message?.displayText == (expected.isEmpty ? nil : "You: " + expected))
            #expect(AgentListMessageMember.workspacePreview(in: [member], collapsed: true)?.text ==
                    (expected.isEmpty ? nil : "Canvas: You: " + expected))
            #expect(message.listPreview(for: "codex") == message)
        }
    }

    @Test(.timeLimit(.minutes(1))) func listSummariesUpdateTheirOwnCellsAndClearOnWithdrawal() async throws {
        let link = RecordingCmuxTransport()
        var refreshes = 0
        let projection = CmuxConsoleProjection(host: Host(address: "test", username: "dev", serverKind: .cmux),
                                               connect: { link }, onChange: { refreshes += 1 })
        let workspace = UUID().uuidString
        let pane = UUID().uuidString
        let neighbor = UUID().uuidString
        func send(_ text: String?, kind: String = "said", state: String = "working", includesPane: Bool = true) throws {
            var first: [String: Any] = ["id": pane, "agent_source": "claude", "agent_state": state, "foreground_pid": 42]
            if let text { first["summary"] = ["k": kind, "text": text, "at": 1_796_155_000_123] as [String: Any] }
            let other: [String: Any] = ["id": neighbor, "agent_source": "codex", "agent_state": "working",
                                        "summary": ["k": "prompt", "text": "Trace the crash", "at": 1_796_155_000_100] as [String: Any]]
            let space: [String: Any] = ["id": workspace, "preview": "wrong owner", "preview_at": 999,
                                        "terminals": includesPane ? [first, other] : [other]]
            let data = try JSONSerialization.data(withJSONObject: ["workspaces": [space], "groups": []])
            let inventory = try JSONDecoder().decode(CmuxInventory.self, from: data)
            link.eventsPipe.continuation.yield(.inventory(generation: 1, inventory))
        }
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(condition())
        }
        projection.start(isActive: true)
        defer { projection.end() }
        link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture"))
        try send("First reply")
        try await waitFor { projection.summaryCells[pane]?.value?.text == "First reply" }
        let cell = try #require(projection.summaryCells[pane])
        let other = try #require(projection.summaryCells[neighbor])
        let before = projection.sidebarRevision
        let initialRefreshes = refreshes
        let changed = Mutex<[String]>([])
        withObservationTracking {
            _ = cell.value
        } onChange: {
            changed.withLock { $0.append("pane") }
        }
        withObservationTracking {
            _ = other.value
        } onChange: {
            changed.withLock { $0.append("neighbor") }
        }
        try send("First reply")
        try send("Latest reply")
        try await waitFor { cell.value?.text == "Latest reply" }
        #expect(projection.sidebarRevision == before)
        #expect(refreshes == initialRefreshes)
        #expect(changed.withLock { $0 } == ["pane"])
        #expect(projection.summaryCells[neighbor] === other)
        let members = [AgentListMessageMember(cell: other, status: .working, name: "mlx-kernel"),
                       AgentListMessageMember(cell: cell, status: .working, name: "kevin")]
        #expect(AgentListMessageMember.workspacePreview(in: members, collapsed: true)?.text == "kevin: Latest reply")
        #expect(AgentListMessageMember.workspacePreview(in: members, collapsed: false) == nil)
        try send("Pick one", kind: "ask")
        try await waitFor { cell.value?.kind == .ask }
        #expect(AgentListMessageMember.workspacePreview(in: members, collapsed: true)?.text == "mlx-kernel: You: Trace the crash")
        #expect(AgentListMessageMember(cell: cell, status: .blocked, name: "kevin").message?.text == "Pick one")
        try send(nil)
        try await waitFor { cell.value == nil }
        #expect(projection.summaryCells[pane] === cell)
        try send(nil, includesPane: false)
        try await waitFor { projection.summaryCells[pane] == nil }
        #expect(cell.value == nil)
        projection.end()
        #expect(other.value == nil)
    }

    @Test func compactPreviewTimeChangesAtElapsedMinuteHourAndDayBoundaries() {
        let start = Date(timeIntervalSince1970: 1_796_155_000.125)
        let style = AgentPreviewAge(since: start)
        for (seconds, label, next) in [(-10.0, "now", 60.0), (0, "now", 60), (59.9, "now", 60),
                                        (60, "1m", 120), (249, "4m", 300), (3_599, "59m", 3_600),
                                        (3_600, "1h", 7_200), (7_200, "2h", 10_800),
                                        (86_399, "23h", 86_400), (86_400, "1d", 172_800),
                                        (259_200, "3d", 345_600)] {
            let date = start.addingTimeInterval(seconds)
            #expect(style.format(date) == label)
            #expect(style.discreteInput(after: date) == start.addingTimeInterval(next))
            if let prior = style.discreteInput(before: date) {
                #expect(style.format(prior) != label)
            } else {
                #expect(label == "now")
            }
        }
    }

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

    /// What cmux sends as `agent_state` is the text of the pane's sidebar status
    /// entry (cmux's own wording), and null once the agent's session ended.
    @Test func everyListedAgentHasAStatusAndTheFilterCountsAddUp() throws {
        let cases: [(terminal: [String: Any], status: AgentStatus)] = [
            (["agent_source": "claude_code", "agent_state": "Running"], .working),
            (["agent_source": "claude_code", "agent_state": "Running subagents"], .working),
            (["agent_source": "codex", "agent_state": "Waiting"], .working),
            (["agent_source": "claude_code", "agent_state": "Claude Code needs input"], .blocked),
            (["agent_source": "codex", "agent_state": "Codex needs input"], .blocked),
            (["agent_source": "amp", "agent_state": "Needs input"], .blocked),
            (["agent_source": "codex", "agent_state": "Codex error"], .error),
            (["agent_source": "claude_code", "agent_state": "Idle"], .idle),
            (["agent_source": "claude_code", "agent_state": NSNull()], .idle),
            (["agent_source": "claude_code", "agent_state": "  "], .idle),
            (["agent_source": "claude_code", "agent_state": "Inactif"], .idle),
            // Claude's verbose status while a tool runs (cmux `describeToolUse`): work, whatever the tool's argument says.
            (["agent_source": "claude_code", "agent_state": "Reading main.swift"], .working),
            (["agent_source": "claude_code", "agent_state": "Editing CmuxOrganization.swift"], .working),
            (["agent_source": "claude_code", "agent_state": "Writing notes.md"], .working),
            (["agent_source": "claude_code", "agent_state": "Running error"], .working),
            (["agent_source": "claude_code", "agent_state": "Running error.log"], .working),
            (["agent_source": "claude_code", "agent_state": "Searching *.swift"], .working),
            (["agent_source": "claude_code", "agent_state": "Grep needs input"], .working),
            (["agent_source": "claude_code", "agent_state": "Fetching URL"], .working),
            (["agent_source": "claude_code", "agent_state": "Search: error"], .working),
            (["agent_source": "claude_code", "agent_state": "Web search"], .working),
            (["agent_source": "claude_code", "agent_state": "Thinking"], .working),
            // Codex's failures, as cmux words them.
            (["agent_source": "codex", "agent_state": "Codex rate limit"], .error),
            (["agent_source": "codex", "agent_state": "Codex auth error"], .error),
            (["agent_source": "codex", "agent_state": "Codex network error"], .error),
            // Text no hook is known to write says nothing readable, and a tool's own argument is no attention signal.
            (["agent_source": "claude_code", "agent_state": "Fix the login error"], .idle),
            (["agent_source": "claude_code", "agent_state": "TodoWrite"], .idle),
            (["foreground_executable": "/Users/dev/bin/omp"], .idle),
            (["foreground_executable": "/opt/bin/agy"], .idle),
        ]
        let terminals: [[String: Any]] = cases.enumerated().map { index, entry in
            var terminal = entry.terminal
            terminal["id"] = UUID().uuidString
            terminal["title"] = "Terminal \(index)"
            return terminal
        }
        let json: [String: Any] = [
            "groups": [],
            "workspaces": [["id": UUID().uuidString, "window_id": UUID().uuidString, "title": "Build",
                            "current_directory": "/work", "is_selected": false, "is_pinned": false,
                            "unread_count": 0, "has_unread": false, "terminals": terminals]],
        ]
        let inventory = try JSONDecoder().decode(CmuxInventory.self, from: JSONSerialization.data(withJSONObject: json))
        let builder = ConsolePaneRowBuilder(host: Host(address: "mac", username: "dev", serverKind: .cmux),
                                            inventory: CmuxOrganization.snapshot(inventory))
        let agents = builder.agentRows(liveChange: { _ in nil })
        #expect(agents.count == cases.count)
        for (index, entry) in cases.enumerated() {
            let id = try #require(terminals[index]["id"] as? String)
            #expect(agents[id]?.agent.status == entry.status, "terminal \(index) \(entry.terminal)")
        }
        // The four filter choices' counts add up to the Agents listed.
        let counts = Dictionary(grouping: agents.values.map { ConsoleAgentStatusFilter($0.agent.status) }) { $0 }
            .mapValues(\.count)
        #expect(ConsoleAgentStatusFilter.allCases.map { counts[$0] ?? 0 }.reduce(0, +) == agents.count)
        #expect(counts == [.working: 14, .blocked: 7, .idle: 8])
        // Choosing any one filter, an agent shows under exactly one of them.
        for agent in agents.values {
            let shown = ConsoleAgentStatusFilter.allCases.filter { Set([$0]).admits(agent) }
            #expect(shown.count == 1, "\(agent.agent.status.rawValue)")
        }
    }

    @Test func agyBlockedOrAskSummaryProjectsToBlockedAndClearsWhenIdleOrWorking() throws {
        let workspaceID = UUID().uuidString
        let blockedPane = UUID().uuidString
        let idlePane = UUID().uuidString
        let stamp = 1_796_308_000_000
        let json: [String: Any] = [
            "groups": [],
            "workspaces": [[
                "id": workspaceID,
                "title": "snapshot-tool",
                "current_directory": "/work/prune",
                "is_selected": false,
                "is_pinned": false,
                "unread_count": 0,
                "has_unread": false,
                "terminals": [
                    [
                        "id": blockedPane,
                        "title": "Antigravity",
                        "agent_source": "antigravity",
                        "agent_state": "Running",
                        "summary": ["k": "ask", "text": "Which target?", "at": stamp],
                    ],
                    [
                        "id": idlePane,
                        "title": "Canvas Physics Engine",
                        "agent_source": "antigravity",
                        "agent_state": "idle",
                        "summary": ["k": "said", "text": "Committed 7cf5073.", "at": stamp - 9 * 3600 * 1000],
                    ],
                ],
            ]],
        ]
        let inventory = try JSONDecoder().decode(CmuxInventory.self, from: JSONSerialization.data(withJSONObject: json))
        let builder = ConsolePaneRowBuilder(
            host: Host(address: "mac", username: "dev", serverKind: .cmux),
            inventory: CmuxOrganization.snapshot(inventory))
        let agents = builder.agentRows(liveChange: { _ in nil })
        #expect(agents[blockedPane]?.agent.status == .blocked)
        #expect(agents[idlePane]?.agent.status == .idle)
        #expect(ConsoleAgentStatusFilter(.blocked) == .blocked)
        #expect(ConsoleAgentStatusFilter(.idle) == .idle)
    }

    @Test func aStatusNoOneCouldReadStillLandsInTheIdleFilter() {
        #expect(ConsoleAgentStatusFilter(.unknown) == .idle)
        #expect(ConsoleAgentStatusFilter(AgentStatus(rawValue: "mystery")) == .idle)
        #expect(ConsoleAgentStatusFilter(.error) == .blocked)
    }
}

actor RecordingCmuxTransport: CmuxTransport, HostHelperConnection {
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
    private var probeOutcome = true
    private(set) var probeCount = 0
    private(set) var abandonCount = 0
    func setProbeOutcome(_ alive: Bool) { probeOutcome = alive }
    func probe(timeout: Duration) async -> Bool {
        probeCount += 1
        return probeOutcome
    }
    func close() { eventsPipe.continuation.finish() }
    func abandon() {
        abandonCount += 1
        close()
    }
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

extension CmuxConsoleProjectionTests {
    /// One link per dial, as the app makes them.
    private actor Dials {
        private(set) var links: [RecordingCmuxTransport] = []
        func next() -> RecordingCmuxTransport {
            links.append(RecordingCmuxTransport())
            return links[links.count - 1]
        }
    }

    private func announce(_ pane: String, generation: Int, on link: RecordingCmuxTransport) throws {
        for event in [#"{"t":"connected","gen":\#(generation),"socket":"test.sock"}"#,
                      #"{"t":"inventory","gen":\#(generation),"groups":[],"workspaces":[{"id":"\#(UUID().uuidString)","title":"work","terminals":[{"id":"\#(pane)","title":"shell","is_ready":true}]}]}"#] {
            link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(event.utf8))))
        }
    }

    /// A terminal view on `pane`: its session, and how its run ends.
    private func watch(
        _ project: CmuxConsoleProjection, _ pane: String
    ) async throws -> (session: TerminalAttachSession, run: Task<Void, any Error>) {
        let (opened, feed) = AsyncStream.makeStream(of: TerminalAttachSession.self)
        let handler = TerminalSessionHandler { session in
            feed.yield(session)
            for try await _ in session.output {}
        }
        let runner = project.terminalRunner()
        let request = TerminalAttachRequest(target: .terminal(pane), cols: 80, rows: 24)
        let run = Task {
            defer { feed.finish() }
            try await runner(request, handler)
        }
        var sessions = opened.makeAsyncIterator()
        return (try #require(await sessions.next()), run)
    }

    enum StreamEnding: CaseIterable {
        case quiet, channelError, cancelled
    }

    /// A write that fails, expires or is cancelled mid-line ends the loop's exec.
    @Test(.timeLimit(.minutes(1)), arguments: StreamEnding.allCases)
    func anEndedEventStreamOpensANewConnection(ending: StreamEnding) async throws {
        let dials = Dials()
        let pane = UUID().uuidString
        let project = CmuxConsoleProjection(host: Host(address: "mac", username: "dev", serverKind: .cmux),
                                            connect: { await dials.next() }, onChange: {})
        defer { project.end() }
        project.start(isActive: true)
        while await dials.links.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let first = await dials.links[0]
        try announce(pane, generation: 1, on: first)
        while project.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        let reader = UUID()
        let old = try await project.openSurface(pane, user: reader)
        switch ending {
        case .quiet: first.eventsPipe.continuation.finish()
        case .channelError: first.eventsPipe.continuation.finish(throwing: TransportError.channelFailed(detail: "closed"))
        case .cancelled: first.eventsPipe.continuation.finish(throwing: CancellationError())
        }
        while await dials.links.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(throws: CmuxFailure.notConnected) { try project.require(old, user: reader) }
        let second = await dials.links[1]
        try announce(pane, generation: 2, on: second)
        while project.status != .connected { try await Task.sleep(for: .milliseconds(5)) }
        _ = try await project.openSurface(pane, user: UUID())
        #expect(await second.commands.map(\.1) == [.attach(surfaceID: pane)])
    }

    @Test(.timeLimit(.minutes(1))) func aClosedAttachmentOfAListedPaneIsAttachedAgain() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        await link.paint { _ in
            let line = #"{"t":"grid","gen":1,"surface_id":"\#(pane)","attachment":"held","seq":1,"grid":{"format":"cmux.render-grid.v1","columns":80,"rows":24,"row_spans":[]}}"#
            return CmuxEvent(line: Data(line.utf8))
        }
        let view = try await watch(project, pane)
        let screen = try await project.openSurface(pane, user: UUID())
        while screen.grid == nil { try await Task.sleep(for: .milliseconds(5)) }
        let line = #"{"t":"detached","gen":1,"surface_id":"\#(pane)","attachment":"held","reason":"closed"}"#
        link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(line.utf8))))
        await #expect(throws: TerminalProgramEnd.restarted) { try await view.run.value }
        // One that never painted ends for good, so a pane cmux lists but cannot
        // show is not attached over and over.
        await link.paint(nil)
        let unpainted = try await watch(project, pane)
        link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(line.utf8))))
        await #expect(throws: TerminalProgramEnd.finished) { try await unpainted.run.value }
        // A pane that is gone answers the next attach so, and its terminal is over.
        await link.script { _ in throw CmuxFailure.command(.init(code: .notFound, message: "gone")) }
        await #expect(throws: TerminalProgramEnd.finished) { try await project.openSurface(pane, user: UUID()) }
    }

    @Test(.timeLimit(.minutes(1))) func anAttachTheHostCannotMakeSaysWhy() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        await link.script { _ in throw CmuxFailure.command(.init(code: .expired, message: "late")) }
        await #expect(throws: TransportError.timedOut) { try await project.openSurface(pane, user: UUID()) }
        for code in [CmuxCommandError.Code.disconnected, .superseded, .stale] {
            await link.script { _ in throw CmuxFailure.command(.init(code: code, message: "away")) }
            do {
                _ = try await project.openSurface(pane, user: UUID())
                Issue.record("Attached through \(code.rawValue)")
            } catch TransportError.sshUnreachable {}
        }
        await link.script { _ in throw CmuxFailure.command(.init(code: .init(rawValue: "viewport_transition"), message: "busy resizing")) }
        do {
            _ = try await project.openSurface(pane, user: UUID())
            Issue.record("Attached through cmux's own refusal")
        } catch TransportError.hostFeatureUnavailable(let detail) {
            #expect(detail.contains("busy resizing"))
        }
    }

    private actor Refusals {
        private var left: Int
        init(_ left: Int) { self.left = left }
        func refuses() -> Bool {
            defer { left -= 1 }
            return left > 0
        }
    }

    private func refusal(_ code: CmuxCommandError.Code) -> CmuxFailure {
        .command(.init(code: code, message: "refused"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [CmuxCommandError.Code.expired, .busy])
    func aSizeTheHostRefusesAsTooLateLeavesTheTerminalOpen(code: CmuxCommandError.Code) async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let view = try await watch(project, pane)
        let failure = refusal(code)
        await link.script { command in
            if case .viewport = command { throw failure }
        }
        let ownership = try #require(view.session.sizeOwnership)
        #expect(await ownership.take() == .refused)
        try await view.session.sendAcknowledged(Data("a".utf8))
        #expect(await link.commands.last?.1 == .input(RecordingCmuxTransport.held(pane), text: "a", paste: false))
        await view.session.end()
        try await view.run.value
    }

    /// A line missing what was refused must never be run by the Return behind it.
    @Test(.timeLimit(.minutes(1)), arguments: [CmuxCommandError.Code.expired, .busy])
    func aRefusedKeystrokeDropsEverythingQueuedBehindItAndSaysSo(code: CmuxCommandError.Code) async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let view = try await watch(project, pane)
        let gate = ScriptedTransportCallGate()
        let failure = refusal(code)
        await link.script { command in
            guard case .input = command else { return }
            await gate.waitUntilOpen()
            throw failure
        }
        view.session.send(Data("rm -r ".utf8))
        await gate.waitForEntry()
        view.session.send(Data("scratch".utf8))
        view.session.send(Data([0x0D]))
        view.session.paster?.paste("pasted behind it")
        await gate.open()
        await #expect(throws: CmuxConsoleProjection.inputTooLate) { try await view.run.value }
        let typed = await link.commands.map(\.1).filter {
            switch $0 {
            case .input, .key: true
            default: false
            }
        }
        #expect(typed == [.input(RecordingCmuxTransport.held(pane), text: "rm -r ", paste: false)])
        #expect(AttachTerminalStore.message(for: CmuxConsoleProjection.inputTooLate).contains("nothing after it"))
        await #expect(throws: TerminalAttachInputError.sessionEnded) {
            try await view.session.sendAcknowledged(Data([0x0D]))
        }
    }

    private func waitsFor(_ command: CmuxCommand, count: Int = 1, on link: RecordingCmuxTransport) async throws {
        while await link.commands.filter({ $0.1 == command }).count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The Host may have applied a size whose answer never came, and renews it
    /// for as long as the attachment stands.
    @Test(.timeLimit(.minutes(1))) func aSizeWhoseAnswerWasLostIsStillGivenBack() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let view = try await watch(project, pane)
        await link.script { command in
            if case .viewport = command { throw CmuxFailure.deliveryUnknown }
        }
        let ownership = try #require(view.session.sizeOwnership)
        #expect(await ownership.take() == .unknown)
        ownership.viewerLeft()
        try await waitsFor(.clearViewport(RecordingCmuxTransport.held(pane)), on: link)
        await view.session.end()
        try await view.run.value
    }

    @Test(.timeLimit(.minutes(1))) func aSecondViewersRefusedSizeLeavesTheFirstToGiveItsOwnBack() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let first = try await watch(project, pane)
        let second = try await watch(project, pane)
        let firstSize = try #require(first.session.sizeOwnership)
        let secondSize = try #require(second.session.sizeOwnership)
        #expect(await firstSize.take() == .taken)
        let failure = refusal(.busy)
        await link.script { command in
            if case .viewport = command { throw failure }
        }
        #expect(await secondSize.take() == .refused)
        firstSize.viewerLeft()
        try await waitsFor(.clearViewport(RecordingCmuxTransport.held(pane)), on: link)
        await first.session.end()
        await second.session.end()
        try await first.run.value
        try await second.run.value
    }

    /// The first viewer cannot clear while the second may hold the size, and
    /// must not take that as done.
    @Test(.timeLimit(.minutes(1))) func aClearAnotherViewerStandsInTheWayOfIsAskedAgain() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let first = try await watch(project, pane)
        let second = try await watch(project, pane)
        let firstSize = try #require(first.session.sizeOwnership)
        let secondSize = try #require(second.session.sizeOwnership)
        #expect(await firstSize.take() == .taken)
        await link.script { command in
            if case .viewport = command { throw CmuxFailure.deliveryUnknown }
        }
        #expect(await secondSize.take() == .unknown)
        firstSize.viewerLeft()
        try await Task.sleep(for: .milliseconds(200))
        let clear = CmuxCommand.clearViewport(RecordingCmuxTransport.held(pane))
        #expect(await link.commands.filter { $0.1 == clear }.isEmpty)
        secondSize.viewerLeft()
        // Once the second's is answered, the first's own question goes through.
        try await waitsFor(clear, count: 2, on: link)
        await first.session.end()
        await second.session.end()
        try await first.run.value
        try await second.run.value
    }

    @Test(.timeLimit(.minutes(1)), arguments: [1, 100])
    func aRefusedDetachIsAskedAgainAndTheSizeIsStillGivenBack(refusals: Int) async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let view = try await watch(project, pane)
        let ownership = try #require(view.session.sizeOwnership)
        #expect(await ownership.take() == .taken)
        let failure = refusal(.busy)
        let host = Refusals(refusals)
        await link.script { command in
            guard case .detach = command else { return }
            if await host.refuses() { throw failure }
        }
        await view.session.end()
        try await view.run.value
        let held = RecordingCmuxTransport.held(pane)
        let commands = await link.commands.map(\.1)
        #expect(commands.filter { $0 == .detach(held) }.count > 1)
        let lastDetach = try #require(commands.lastIndex(of: .detach(held)))
        #expect(commands[lastDetach...].contains(.clearViewport(held)))
    }

    @Test(.timeLimit(.minutes(1))) func aPaneWhoseAttachmentKeepsEndingStopsBeingReattached() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        await link.paint { _ in
            let line = #"{"t":"grid","gen":1,"surface_id":"\#(pane)","attachment":"held","seq":1,"grid":{"format":"cmux.render-grid.v1","columns":80,"rows":24,"row_spans":[]}}"#
            return CmuxEvent(line: Data(line.utf8))
        }
        let line = #"{"t":"detached","gen":1,"surface_id":"\#(pane)","attachment":"held","reason":"closed"}"#
        let closed = try #require(CmuxEvent(line: Data(line.utf8)))
        func closeOne() async throws -> Task<Void, any Error> {
            let view = try await watch(project, pane)
            let screen = try await project.openSurface(pane, user: UUID())
            while screen.grid == nil { try await Task.sleep(for: .milliseconds(5)) }
            link.eventsPipe.continuation.yield(closed)
            return view.run
        }
        for _ in 0..<2 {
            let run = try await closeOne()
            await #expect(throws: TerminalProgramEnd.restarted) { try await run.value }
        }
        let run = try await closeOne()
        await #expect(throws: CmuxConsoleProjection.keepsEndingAttachments) { try await run.value }
    }
}

extension CmuxConsoleProjectionTests {
    /// Every size asked of the Host, and every clear.
    private func sizing(_ link: RecordingCmuxTransport) async -> [CmuxCommand] {
        await link.commands.map(\.1).filter {
            switch $0 {
            case .viewport, .clearViewport: true
            default: false
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aShownTerminalFitsWithoutATapAndGivesTheSizeBackWhenLeft() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let store = AttachTerminalStore(target: .terminal(pane), runTerminal: project.terminalRunner())
        store.viewDidResize(cols: 40, rows: 20)
        let held = RecordingCmuxTransport.held(pane)
        let asked = CmuxCommand.viewport(held, columns: 40, rows: 20, take: true)
        try await waitsFor(asked, on: link)
        store.setViewed(false)
        try await waitsFor(.clearViewport(held), on: link)
        store.setViewed(true)
        try await waitsFor(asked, count: 2, on: link)
        store.sceneDidEnterBackground()
        try await waitsFor(.clearViewport(held), count: 2, on: link)
        #expect(await sizing(link) == [asked, .clearViewport(held), asked, .clearViewport(held)])
        await store.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aTerminalOpenedBehindChatSizesNothingUntilItIsShown() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let store = AttachTerminalStore(
            target: .terminal(pane), isViewed: false, runTerminal: project.terminalRunner())
        store.viewDidResize(cols: 40, rows: 20)
        try await waitsFor(.attach(surfaceID: pane), on: link)
        store.viewDidResize(cols: 50, rows: 20)
        try await Task.sleep(for: .milliseconds(500))
        #expect(await sizing(link).isEmpty)
        store.setViewed(true)
        let fitted = CmuxCommand.viewport(RecordingCmuxTransport.held(pane), columns: 50, rows: 20, take: true)
        try await waitsFor(fitted, on: link)
        await store.stop()
    }
}

extension CmuxConsoleProjectionTests {
    private func sizes(_ link: RecordingCmuxTransport) async -> [CmuxCommand] {
        await link.commands.map(\.1).filter {
            if case .viewport = $0 { true } else { false }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aResizeTheLoopNoLongerAcceptsGivesUpTheClaim() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let view = try await watch(project, pane)
        await link.script { command in
            guard case .viewport(_, _, _, false) = command else { return }
            throw CmuxFailure.command(.init(code: .notOwner, message: "taken over"))
        }
        let ownership = try #require(view.session.sizeOwnership)
        #expect(await ownership.take() == .taken)
        view.session.resize(cols: 50, rows: 20)
        while await sizes(link).count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(600))
        let held = RecordingCmuxTransport.held(pane)
        #expect(await sizes(link) == [
            .viewport(held, columns: 80, rows: 24, take: true), .viewport(held, columns: 50, rows: 20),
        ])
        await view.session.end()
        try await view.run.value
    }

    /// Two views of one pane share its attachment, so the Host cannot tell a
    /// late resize from the first apart from the second's own.
    @Test(.timeLimit(.minutes(1))) func aResizeDueWhileAnotherViewTakesTheSizeIsNeverSent() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let first = try await watch(project, pane)
        let second = try await watch(project, pane)
        let firstSize = try #require(first.session.sizeOwnership)
        let secondSize = try #require(second.session.sizeOwnership)
        #expect(await firstSize.take() == .taken)
        let gate = ScriptedTransportCallGate()
        let held = RecordingCmuxTransport.held(pane)
        let taking = CmuxCommand.viewport(held, columns: 60, rows: 20, take: true)
        await link.script { command in
            if command == taking { await gate.waitUntilOpen() }
        }
        second.session.resize(cols: 60, rows: 20)
        let taken = Task { await secondSize.take() }
        await gate.waitForEntry()
        first.session.resize(cols: 50, rows: 20)
        try await Task.sleep(for: .milliseconds(400))
        await gate.open()
        #expect(await taken.value == .taken)
        #expect(await sizes(link) == [.viewport(held, columns: 80, rows: 24, take: true), taking])
        await first.session.end()
        await second.session.end()
        try await first.run.value
        try await second.run.value
    }
}

extension CmuxConsoleProjectionTests {
    @Test(.timeLimit(.minutes(1))) func theWheelReachesTheHostAndARefusalOfItEndsNothing() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        await link.paint { sequence in
            let line = #"{"t":"grid","gen":1,"surface_id":"\#(pane)","attachment":"held","seq":\#(sequence),"grid":{"format":"cmux.render-grid.v1","columns":80,"rows":24,"active_screen":"alternate","modes":[{"code":1000,"on":true}],"row_spans":[]}}"#
            return CmuxEvent(line: Data(line.utf8))
        }
        let view = try await watch(project, pane)
        let screen = try await project.openSurface(pane, user: UUID())
        while screen.grid == nil { try await Task.sleep(for: .milliseconds(5)) }
        let failure = refusal(.busy)
        await link.script { command in
            if case .scroll = command { throw failure }
        }
        let read = screen.localWrites
        let notches = String(repeating: "\u{1B}[<64;8;5M", count: 3)
        try await view.session.sendAcknowledged(Data(notches.utf8))
        let held = RecordingCmuxTransport.held(pane)
        while await !link.commands.contains(where: {
            if case .scroll(held, 1, 7, 4, _) = $0.1 { true } else { false }
        }) { try await Task.sleep(for: .milliseconds(10)) }
        // A wheel can move a list's selection, so an answer resting on the
        // screen from before it is held.
        let lease = try await project.openChat(pane)
        await #expect(throws: CmuxChatTyping.TypedElsewhere.self) {
            try await lease.writeUnlessTyped(.keys(["1"]), read, { _ in })
        }
        await lease.close()
        try await view.session.sendAcknowledged(Data("a".utf8))
        #expect(await link.commands.last?.1 == .input(held, text: "a", paste: false))
        await view.session.end()
    }
}

extension CmuxConsoleProjectionTests {
    /// The second view's take never happened, so the first still owns the size.
    @Test(.timeLimit(.minutes(1))) func aTakeThatFailsLeavesTheFirstViewToGiveItsSizeBack() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let first = try await watch(project, pane)
        let second = try await watch(project, pane)
        let firstSize = try #require(first.session.sizeOwnership)
        let secondSize = try #require(second.session.sizeOwnership)
        #expect(await firstSize.take() == .taken)
        let gate = ScriptedTransportCallGate()
        let held = RecordingCmuxTransport.held(pane)
        let taking = CmuxCommand.viewport(held, columns: 60, rows: 20, take: true)
        let failure = refusal(.expired)
        await link.script { command in
            guard command == taking else { return }
            await gate.waitUntilOpen()
            throw failure
        }
        second.session.resize(cols: 60, rows: 20)
        let taken = Task { await secondSize.take() }
        await gate.waitForEntry()
        first.session.resize(cols: 50, rows: 20)
        try await Task.sleep(for: .milliseconds(400))
        await gate.open()
        #expect(await taken.value == .refused)
        firstSize.viewerLeft()
        try await waitsFor(.clearViewport(held), on: link)
        await first.session.end()
        await second.session.end()
        try await first.run.value
        try await second.run.value
    }
}

extension CmuxConsoleProjectionTests {
    /// Chat lets its attach go between reading a card and answering it.
    @Test(.timeLimit(.minutes(1))) func typingBetweenTwoAttachesStillCountsAgainstAnEarlierRead() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        await link.paint { sequence in
            let line = #"{"t":"grid","gen":1,"surface_id":"\#(pane)","attachment":"held","seq":\#(sequence),"grid":{"anchor":"screen","format":"cmux.render-grid.v1","columns":80,"rows":24,"row_spans":[]}}"#
            return CmuxEvent(line: Data(line.utf8))
        }
        let reader = UUID()
        let read = try await project.openSurface(pane, user: reader)
        while read.grid == nil { try await Task.sleep(for: .milliseconds(5)) }
        let mark = read.localWrites
        await project.release(read, user: reader)
        let view = try await watch(project, pane)
        try await view.session.sendAcknowledged(Data("a".utf8))
        await view.session.end()
        try await view.run.value
        let lease = try await project.openChat(pane)
        await #expect(throws: CmuxChatTyping.TypedElsewhere.self) {
            try await lease.writeUnlessTyped(.keys(["1"]), mark, { _ in })
        }
        await lease.close()
    }
}

extension CmuxConsoleProjectionTests {
    /// A view on a pane whose program takes the wheel, once a screen is up.
    private func wheelView(
        _ project: CmuxConsoleProjection, _ pane: String, on link: RecordingCmuxTransport
    ) async throws -> (session: TerminalAttachSession, run: Task<Void, any Error>) {
        await link.paint { sequence in
            let line = #"{"t":"grid","gen":1,"surface_id":"\#(pane)","attachment":"held","seq":\#(sequence),"grid":{"format":"cmux.render-grid.v1","columns":80,"rows":24,"active_screen":"alternate","modes":[{"code":1000,"on":true}],"row_spans":[]}}"#
            return CmuxEvent(line: Data(line.utf8))
        }
        let view = try await watch(project, pane)
        let screen = try await project.openSurface(pane, user: UUID())
        while screen.grid == nil { try await Task.sleep(for: .milliseconds(5)) }
        return view
    }

    @Test(.timeLimit(.minutes(1))) func anotherViewsKeyNeverPrecedesTheDeletesOfAnOldCorrection() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let a = try await watch(project, pane)
        let b = try await watch(project, pane)
        let editor = try #require(a.session.cmuxPane)
        let held = RecordingCmuxTransport.held(pane)
        #expect(editor.replaceText(from: "old", to: "ok", starting: true))
        try await b.session.sendAcknowledged(Data("X".utf8))
        try await a.session.sendAcknowledged(Data("!".utf8))
        let text = await link.commands.map(\.1).compactMap { command -> String? in
            guard case .input(held, let text, false) = command else { return nil }
            return text
        }
        #expect(text == ["\u{7f}\u{7f}k", "X", "!"] || text == ["X", "!"])
        await a.session.end()
        await b.session.end()
        try await a.run.value
        try await b.run.value
    }

    @Test(.timeLimit(.minutes(1))) func aClickWaitingForThePaneDropsIfAnotherViewAcceptsAKey() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let a = try await wheelView(project, pane, on: link)
        let b = try await watch(project, pane)
        let editor = try #require(a.session.cmuxPane)
        let surface = try await project.openSurface(pane, user: UUID())
        let gate = ScriptedTransportCallGate()
        let holding = Task { try await surface.writes.inTurn { await gate.waitUntilOpen() } }
        await gate.waitForEntry()
        let cell = try #require(editor.mouseTarget(column: 7, row: 4, size: .init(columns: 80, rows: 24),
                                                   viewport: Array(repeating: "", count: 24)))
        editor.click(cell)
        b.session.send(Data("X".utf8))
        await gate.open()
        try await holding.value
        // Drain the first queue with a motion report, which does not itself invalidate a click.
        try await a.session.sendAcknowledged(Data("\u{1b}[<32;8;5M".utf8))
        let clicked = await link.commands.contains { if case .click = $0.1 { true } else { false } }
        #expect(!clicked)
        await a.session.end()
        await b.session.end()
        try await a.run.value
        try await b.run.value
    }

    private var threeNotches: Data { Data(String(repeating: "\u{1B}[<64;8;5M", count: 3).utf8) }

    private func scrolls(_ link: RecordingCmuxTransport) async -> Int {
        await link.commands.filter { if case .scroll = $0.1 { true } else { false } }.count
    }

    /// A scroll answered late holds typing no longer than it could still leave.
    @Test(.timeLimit(.minutes(1))) func aKeyDoesNotWaitForAScrollsSlowAnswer() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let view = try await wheelView(project, pane, on: link)
        let second = try await watch(project, pane)
        let gate = ScriptedTransportCallGate()
        await link.script { command in
            if case .scroll = command { await gate.waitUntilOpen() }
        }
        let surface = try await project.openSurface(pane, user: UUID())
        try await view.session.sendAcknowledged(threeNotches)
        await gate.waitForEntry()
        let held = RecordingCmuxTransport.held(pane)
        let own = Task { try await view.session.sendAcknowledged(Data("a".utf8)) }
        let other = Task { try await second.session.sendAcknowledged(Data("b".utf8)) }
        try await Task.sleep(for: .milliseconds(800))
        let sent = await link.commands.map(\.1).filter {
            switch $0 {
            case .scroll, .input: true
            default: false
            }
        }
        #expect(sent.count == 3)
        if case .scroll? = sent.first {} else { Issue.record("The key went ahead of the scroll") }
        #expect(sent.contains(.input(held, text: "a", paste: false)))
        #expect(sent.contains(.input(held, text: "b", paste: false)))
        // The scroll is still out, so nothing checked may leave, not even over a
        // read that counted both keys.
        try await own.value
        try await other.value
        let read = surface.localWrites
        let lease = try await project.openChat(pane)
        await #expect(throws: CmuxChatTyping.TypedElsewhere.self) {
            try await lease.writeUnlessTyped(.keys(["1"]), read, { _ in })
        }
        await lease.close()
        await gate.open()
        await view.session.end()
        await second.session.end()
        try await view.run.value
        try await second.run.value
    }

    @Test(.timeLimit(.minutes(1))) func aScrollBehindASlowKeyIsDroppedRatherThanSentLate() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let view = try await wheelView(project, pane, on: link)
        let second = try await watch(project, pane)
        let gate = ScriptedTransportCallGate()
        await link.script { command in
            if case .input = command { await gate.waitUntilOpen() }
        }
        let key = Task { try await second.session.sendAcknowledged(Data("a".utf8)) }
        await gate.waitForEntry()
        try await view.session.sendAcknowledged(threeNotches)
        try await Task.sleep(for: .milliseconds(500))
        #expect(await scrolls(link) == 0)
        await gate.open()
        try await key.value
        try await Task.sleep(for: .milliseconds(200))
        #expect(await scrolls(link) == 0)
        await view.session.end()
        await second.session.end()
        try await view.run.value
        try await second.run.value
    }
}

extension CmuxConsoleProjectionTests {
    /// Neither later view ever held the size, whichever refusal comes first.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func twoTakesThatFailLeaveTheFirstViewItsSize(refusedInTheOrderAsked: Bool) async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let first = try await watch(project, pane)
        let second = try await watch(project, pane)
        let third = try await watch(project, pane)
        let firstSize = try #require(first.session.sizeOwnership)
        let secondSize = try #require(second.session.sizeOwnership)
        let thirdSize = try #require(third.session.sizeOwnership)
        #expect(await firstSize.take() == .taken)
        let held = RecordingCmuxTransport.held(pane)
        let secondTake = CmuxCommand.viewport(held, columns: 60, rows: 20, take: true)
        let thirdTake = CmuxCommand.viewport(held, columns: 50, rows: 20, take: true)
        let secondGate = ScriptedTransportCallGate()
        let thirdGate = ScriptedTransportCallGate()
        let failure = refusal(.expired)
        await link.script { command in
            guard command == secondTake || command == thirdTake else { return }
            await (command == secondTake ? secondGate : thirdGate).waitUntilOpen()
            throw failure
        }
        second.session.resize(cols: 60, rows: 20)
        let secondTaken = Task { await secondSize.take() }
        await secondGate.waitForEntry()
        third.session.resize(cols: 50, rows: 20)
        let thirdTaken = Task { await thirdSize.take() }
        await thirdGate.waitForEntry()
        if refusedInTheOrderAsked {
            await secondGate.open()
            #expect(await secondTaken.value == .refused)
            await thirdGate.open()
            #expect(await thirdTaken.value == .refused)
        } else {
            await thirdGate.open()
            #expect(await thirdTaken.value == .refused)
            await secondGate.open()
            #expect(await secondTaken.value == .refused)
        }
        first.session.resize(cols: 70, rows: 20)
        try await waitsFor(.viewport(held, columns: 70, rows: 20), on: link)
        firstSize.viewerLeft()
        try await waitsFor(.clearViewport(held), on: link)
        await first.session.end()
        await second.session.end()
        await third.session.end()
        try await first.run.value
        try await second.run.value
        try await third.run.value
    }
}

extension CmuxConsoleProjectionTests {
    /// The Host applies takes in the order asked, whichever answer is heard first.
    @Test(.timeLimit(.minutes(1))) func aTakeAnsweredLateTakesNothingBackFromALaterOne() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let first = try await watch(project, pane)
        let second = try await watch(project, pane)
        let third = try await watch(project, pane)
        let firstSize = try #require(first.session.sizeOwnership)
        let secondSize = try #require(second.session.sizeOwnership)
        let thirdSize = try #require(third.session.sizeOwnership)
        #expect(await firstSize.take() == .taken)
        let held = RecordingCmuxTransport.held(pane)
        let secondTake = CmuxCommand.viewport(held, columns: 60, rows: 20, take: true)
        let thirdTake = CmuxCommand.viewport(held, columns: 50, rows: 20, take: true)
        let secondGate = ScriptedTransportCallGate()
        let thirdGate = ScriptedTransportCallGate()
        await link.script { command in
            if command == secondTake { await secondGate.waitUntilOpen() }
            if command == thirdTake { await thirdGate.waitUntilOpen() }
        }
        second.session.resize(cols: 60, rows: 20)
        let secondTaken = Task { await secondSize.take() }
        await secondGate.waitForEntry()
        third.session.resize(cols: 50, rows: 20)
        let thirdTaken = Task { await thirdSize.take() }
        await thirdGate.waitForEntry()
        await thirdGate.open()
        #expect(await thirdTaken.value == .taken)
        third.session.resize(cols: 70, rows: 20)
        try await waitsFor(.viewport(held, columns: 70, rows: 20), on: link)
        thirdSize.viewerLeft()
        try await waitsFor(.clearViewport(held), on: link)
        await secondGate.open()
        #expect(await secondTaken.value == .refused)
        second.session.resize(cols: 80, rows: 20)
        try await Task.sleep(for: .milliseconds(500))
        let late = await sizing(link).filter { $0 == .viewport(held, columns: 80, rows: 20) }
        #expect(late.isEmpty)
        await first.session.end()
        await second.session.end()
        await third.session.end()
        try await first.run.value
        try await second.run.value
        try await third.run.value
    }

    @Test(.timeLimit(.minutes(1))) func aSizeTakenOnTheHostIsLostToEveryViewThatHadOrAskedForIt() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let first = try await watch(project, pane)
        let second = try await watch(project, pane)
        let firstSize = try #require(first.session.sizeOwnership)
        let secondSize = try #require(second.session.sizeOwnership)
        #expect(await firstSize.take() == .taken)
        let held = RecordingCmuxTransport.held(pane)
        let firstTake = CmuxCommand.viewport(held, columns: 80, rows: 24, take: true)
        let secondTake = CmuxCommand.viewport(held, columns: 60, rows: 20, take: true)
        let gate = ScriptedTransportCallGate()
        await link.script { command in
            if command == secondTake { await gate.waitUntilOpen() }
        }
        second.session.resize(cols: 60, rows: 20)
        let secondTaken = Task { await secondSize.take() }
        await gate.waitForEntry()
        let lost = #"{"t":"viewport","gen":1,"surface_id":"\#(pane)","attachment":"held","active":false,"reason":"taken_over"}"#
        link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(lost.utf8))))
        try await Task.sleep(for: .milliseconds(300))
        await gate.open()
        #expect(await secondTaken.value == .refused)
        // A view that still held the size would ask for nothing.
        #expect(await firstSize.fit() == .taken)
        let takes = await sizing(link).filter { $0 == firstTake }
        #expect(takes.count == 2)
        await first.session.end()
        await second.session.end()
        try await first.run.value
        try await second.run.value
    }
}

extension CmuxConsoleProjectionTests {
    /// What another view asks after the loss, while the earlier take is out.
    enum Retake: CaseIterable {
        case none, taken, refusedAfterTheEarlierAnswer
    }

    /// A take out while the loss is heard may have been applied before it or
    /// after it, and both look the same here. Either way no view claims the size,
    /// so the Host is asked to hold none, unless a later take holds it.
    @Test(.timeLimit(.minutes(1)), arguments: Retake.allCases)
    func aTakeAnsweredAfterALossLeavesNoSizeUnclaimed(retake: Retake) async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await listed(link, pane: pane)
        defer { project.end() }
        let first = try await watch(project, pane)
        let second = try await watch(project, pane)
        let third = try await watch(project, pane)
        let firstSize = try #require(first.session.sizeOwnership)
        let secondSize = try #require(second.session.sizeOwnership)
        let thirdSize = try #require(third.session.sizeOwnership)
        #expect(await firstSize.take() == .taken)
        let held = RecordingCmuxTransport.held(pane)
        let secondTake = CmuxCommand.viewport(held, columns: 60, rows: 20, take: true)
        let thirdTake = CmuxCommand.viewport(held, columns: 50, rows: 20, take: true)
        let secondGate = ScriptedTransportCallGate()
        let thirdGate = ScriptedTransportCallGate()
        let failure = refusal(.expired)
        await link.script { command in
            if command == secondTake { await secondGate.waitUntilOpen() }
            guard command == thirdTake, retake == .refusedAfterTheEarlierAnswer else { return }
            await thirdGate.waitUntilOpen()
            throw failure
        }
        second.session.resize(cols: 60, rows: 20)
        let secondTaken = Task { await secondSize.take() }
        await secondGate.waitForEntry()
        let lost = #"{"t":"viewport","gen":1,"surface_id":"\#(pane)","attachment":"held","active":false,"reason":"taken_over"}"#
        link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(lost.utf8))))
        try await Task.sleep(for: .milliseconds(300))
        third.session.resize(cols: 50, rows: 20)
        let thirdTaken = Task { () -> TerminalSizeTake in
            if retake == .none { return .notSent }
            return await thirdSize.take()
        }
        if retake == .taken { #expect(await thirdTaken.value == .taken) }
        if retake == .refusedAfterTheEarlierAnswer { await thirdGate.waitForEntry() }
        await secondGate.open()
        #expect(await secondTaken.value == .refused)
        if retake == .refusedAfterTheEarlierAnswer {
            let early = await sizing(link).filter { $0 == .clearViewport(held) }
            #expect(early.isEmpty)
            await thirdGate.open()
            #expect(await thirdTaken.value == .refused)
        }
        let clears = await sizing(link).filter { $0 == .clearViewport(held) }
        #expect(clears.count == (retake == .taken ? 0 : 1))
        if retake == .taken {
            third.session.resize(cols: 70, rows: 20)
            try await waitsFor(.viewport(held, columns: 70, rows: 20), on: link)
        } else {
            #expect(await secondSize.take() == .taken)
        }
        await first.session.end()
        await second.session.end()
        await third.session.end()
        try await first.run.value
        try await second.run.value
        try await third.run.value
    }
}

extension CmuxConsoleProjectionTests {
    /// A pane with an agent of `source` in it, or a bare shell.
    private func agentInventory(_ pane: String, source: String? = "claude") throws -> CmuxInventory {
        var terminal: [String: Any] = ["id": pane, "is_ready": true, "foreground_pid": 42]
        if let source {
            terminal["agent_source"] = source
            terminal["agent_state"] = "working"
        }
        let space: [String: Any] = ["id": UUID().uuidString, "title": "work", "terminals": [terminal]]
        let data = try JSONSerialization.data(withJSONObject: ["groups": [], "workspaces": [space]])
        return try JSONDecoder().decode(CmuxInventory.self, from: data)
    }

    private func reconnect(
        _ link: RecordingCmuxTransport, _ project: CmuxConsoleProjection, generation: Int, inventory: CmuxInventory?
    ) async throws {
        link.eventsPipe.continuation.yield(.connected(generation: generation, socket: "fixture"))
        // The projection takes the event up on its own time.
        while project.generation != generation { try await Task.sleep(for: .milliseconds(5)) }
        guard let inventory else { return }
        link.eventsPipe.continuation.yield(.inventory(generation: generation, inventory))
        while project.isAwaitingSnapshot || project.generation != generation { try await Task.sleep(for: .milliseconds(5)) }
    }

    private func started(_ link: RecordingCmuxTransport, pane: String) async throws -> CmuxConsoleProjection {
        let project = CmuxConsoleProjection(host: Host(address: "mac", username: "dev", serverKind: .cmux),
                                            connect: { link }, onChange: {})
        project.start(isActive: true)
        try await reconnect(link, project, generation: 1, inventory: try agentInventory(pane))
        return project
    }

    @Test(.timeLimit(.minutes(1))) func theInventoryCoreOutlivesAReconnect() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await started(link, pane: pane)
        defer { project.end() }
        let core = try #require(project.inventoryCore)
        try await reconnect(link, project, generation: 2, inventory: nil)
        #expect(project.inventoryCore == nil)
        try await reconnect(link, project, generation: 2, inventory: try agentInventory(pane))
        #expect(project.inventoryCore == core)
    }

    enum Return: CaseIterable {
        case sameAgent, anotherAgent, shellOnly, gone
    }

    /// A reconnect is not the end of a terminal, nor is cmux restarting. A view
    /// held to the core it opened on attaches again by itself once the Host
    /// lists the same agent, and ends only when the Host lists none or another.
    @Test(.timeLimit(.minutes(1)), arguments: Return.allCases, [false, true])
    func aTerminalAttachesAgainAfterAReconnectWhileItsAgentIsListed(returning: Return, cmuxRestarted: Bool) async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await started(link, pane: pane)
        defer { project.end() }
        let pin = TerminalCorePin(joined: project.inventoryCore)
        let (opened, feed) = AsyncStream.makeStream(of: TerminalAttachSession.self)
        let handler = TerminalSessionHandler { session in
            feed.yield(session)
            for try await _ in session.output {}
        }.keeping(to: pin)
        let runner = project.terminalRunner()
        let request = TerminalAttachRequest(target: .terminal(pane), cols: 80, rows: 24)
        let first = Task { () -> Bool in
            do { try await runner(request, handler) } catch {
                if case .sshUnreachable? = error as? TransportError { return true }
            }
            return false
        }
        var sessions = opened.makeAsyncIterator()
        _ = await sessions.next()
        if cmuxRestarted {
            link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(#"{"t":"unavailable","reason":"not_running"}"#.utf8))))
            while !project.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }
        }
        try await reconnect(link, project, generation: 2, inventory: nil)
        // What a view that lost its connection says, so that it tries again.
        #expect(await first.value)
        let second = Task { () -> Bool in
            do { try await runner(request, handler) } catch TerminalProgramEnd.finished { return true } catch {}
            return false
        }
        // The retry comes before the Host's inventory does, and waits for it.
        try await Task.sleep(for: .milliseconds(200))
        let inventory: CmuxInventory
        switch returning {
        case .sameAgent: inventory = try agentInventory(pane)
        case .anotherAgent: inventory = try agentInventory(pane, source: "codex")
        case .shellOnly: inventory = try agentInventory(pane, source: nil)
        case .gone: inventory = try agentInventory(UUID().uuidString)
        }
        try await reconnect(link, project, generation: 2, inventory: inventory)
        if returning == .sameAgent {
            let attached = await sessions.next()
            #expect(attached != nil)
            project.end()
            let ended = await second.value
            #expect(!ended)
        } else {
            #expect(await second.value)
        }
    }
}

extension CmuxConsoleProjectionTests {
    /// What a detail opened on holds to is its own: each of its retries is
    /// checked against it, and another detail opening between them is not.
    @Test(.timeLimit(.minutes(1))) func everyRetryOfAnOldViewEndsWhileAnotherAgentHoldsThePane() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await started(link, pane: pane)
        defer { project.end() }
        let old = TerminalCorePin(joined: project.inventoryCore)
        let (opened, feed) = AsyncStream.makeStream(of: TerminalAttachSession.self)
        func handler(keeping pin: TerminalCorePin) -> TerminalSessionHandler {
            TerminalSessionHandler { session in
                feed.yield(session)
                for try await _ in session.output {}
            }.keeping(to: pin)
        }
        let runner = project.terminalRunner()
        let request = TerminalAttachRequest(target: .terminal(pane), cols: 80, rows: 24)
        let oldHandler = handler(keeping: old)
        let first = Task { try? await runner(request, oldHandler) }
        var sessions = opened.makeAsyncIterator()
        _ = await sessions.next()
        try await reconnect(link, project, generation: 2, inventory: try agentInventory(pane, source: "codex"))
        _ = await first.value
        await #expect(throws: TerminalProgramEnd.finished) { try await runner(request, oldHandler) }
        await #expect(throws: TerminalProgramEnd.finished) { try await runner(request, oldHandler) }
        let freshHandler = handler(keeping: TerminalCorePin(joined: project.inventoryCore))
        let fresh = Task { try? await runner(request, freshHandler) }
        let attached = await sessions.next()
        #expect(attached != nil)
        await #expect(throws: TerminalProgramEnd.finished) { try await runner(request, oldHandler) }
        project.end()
        _ = await fresh.value
    }
}

extension CmuxConsoleProjectionTests {
    /// The occupant can change while the attach is out, so it is checked again
    /// once the attach is back, before the view exists.
    @Test(.timeLimit(.minutes(1))) func aViewIsNotMadeOnceAnotherAgentTookThePaneDuringItsAttach() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let project = try await started(link, pane: pane)
        defer { project.end() }
        let pin = TerminalCorePin(joined: project.inventoryCore)
        let (opened, feed) = AsyncStream.makeStream(of: TerminalAttachSession.self)
        let handler = TerminalSessionHandler { session in
            feed.yield(session)
            for try await _ in session.output {}
        }.keeping(to: pin)
        let runner = project.terminalRunner()
        let request = TerminalAttachRequest(target: .terminal(pane), cols: 80, rows: 24)
        let first = Task { try? await runner(request, handler) }
        var sessions = opened.makeAsyncIterator()
        _ = await sessions.next()
        try await reconnect(link, project, generation: 2, inventory: try agentInventory(pane))
        _ = await first.value
        let gate = ScriptedTransportCallGate()
        await link.script { command in
            if case .attach = command { await gate.waitUntilOpen() }
        }
        let second = Task { () -> Bool in
            do { try await runner(request, handler) } catch TerminalProgramEnd.finished { return true } catch {}
            return false
        }
        await gate.waitForEntry()
        link.eventsPipe.continuation.yield(.inventory(generation: 2, try agentInventory(pane, source: "codex")))
        while project.agentsByPane[pane]?.agent.kind != "codex" { try await Task.sleep(for: .milliseconds(5)) }
        await gate.open()
        let ended = await second.value
        #expect(ended)
        feed.finish()
        let extra = await sessions.next()
        #expect(extra == nil)
    }

    /// A pick from the list is a new detail, and so is one after another
    /// agent took the pane: it keeps nothing of the old one's Composer or pin.
    @Test(.timeLimit(.minutes(1))) func aDetailLeftOnAnotherAgentIsReplacedByANewListPick() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let host = Host(address: "mac", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(host: host, connect: { link }, onChange: {})
        let store = ConsoleStore(makeProjection: { _ in project })
        store.setHosts([host])
        defer {
            store.setHosts([])
            project.end()
        }
        project.start(isActive: true)
        try await reconnect(link, project, generation: 1, inventory: try agentInventory(pane))
        let claude = try #require(project.agentsByPane[pane])
        let cores = ConsoleDetailCores()
        let old = cores.session(for: claude, console: store)
        try await reconnect(link, project, generation: 2, inventory: try agentInventory(pane, source: "codex"))
        let codex = try #require(project.agentsByPane[pane])
        #expect(cores.listSelection(for: .agent(codex.id), console: store) == .leftBehind(.agent(codex.id)))
        // What the detail column checks before it mounts the replacement's Chat.
        #expect(cores.isOnAnotherAgent(codex, console: store))
        // Its raw keys go nowhere either.
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) {
            try await store.sendAgentKeys(["esc"], to: pane, on: host.id, keepingTo: old.corePin)
        }
        #expect(cores.openAnew(.agent(codex.id), console: store))
        let fresh = cores.session(for: codex, console: store)
        #expect(!cores.isOnAnotherAgent(codex, console: store))
        #expect(fresh !== old)
        #expect(fresh.corePin !== old.corePin)
        #expect(!old.corePin.keepsToSameCore(as: fresh.corePin))
        #expect(cores.listSelection(for: .agent(codex.id), console: store) == .agent(codex.id))
    }
}

extension CmuxConsoleProjectionTests {
    /// A detail kept through a reconnect is made again before the Host lists
    /// anything, from the row it last had, and holds to that agent.
    @Test(.timeLimit(.minutes(1))) func aComposerMadeBeforeTheInventoryComesBackHoldsTheAgentItKnew() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let host = Host(address: "mac", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(host: host, connect: { link }, onChange: {})
        let store = ConsoleStore(makeProjection: { _ in project })
        store.setHosts([host])
        defer {
            store.setHosts([])
            project.end()
        }
        project.start(isActive: true)
        try await reconnect(link, project, generation: 1, inventory: try agentInventory(pane))
        let claude = try #require(project.agentsByPane[pane])
        try await reconnect(link, project, generation: 2, inventory: nil)
        #expect(project.agentsByPane[pane] == nil)
        let session = store.composerSession(for: claude)
        link.eventsPipe.continuation.yield(.inventory(generation: 2, try agentInventory(pane, source: "codex")))
        while project.agentsByPane[pane]?.agent.kind != "codex" { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!session.corePin.keepsToAgent("codex", at: pane))
        #expect(store.hasLeftAgent(session.corePin, of: claude.id))
    }
}

extension CmuxConsoleProjectionTests {
    /// An upload that finishes once another agent took the pane pastes
    /// nowhere: the path was meant for the agent it was added to.
    @Test(.timeLimit(.minutes(1))) func anImageThatFinishesAfterAnotherAgentTookThePaneIsNotPasted() async throws {
        let link = RecordingCmuxTransport()
        let pane = UUID().uuidString
        let host = Host(address: "mac", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(host: host, connect: { link }, onChange: {})
        let store = ConsoleStore(makeProjection: { _ in project })
        store.setHosts([host])
        defer {
            store.setHosts([])
            project.end()
        }
        project.start(isActive: true)
        try await reconnect(link, project, generation: 1, inventory: try agentInventory(pane))
        let claude = try #require(project.agentsByPane[pane])
        let old = ConsoleDetailCores().session(for: claude, console: store)
        try await reconnect(link, project, generation: 2, inventory: try agentInventory(pane, source: "codex"))
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) {
            try await store.pasteImagePathIntoInput("/tmp/a.png", paneID: pane, on: host.id, keepingTo: old.corePin)
        }
    }

    @Test(.timeLimit(.minutes(1))) func pendingLaunchedAgentRemainsAttachableBeforeFirstInventorySnapshot() async throws {
        let transport = RecordingCmuxTransport()
        let host = Host(name: "MacBook", address: "MacBook", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(host: host, connect: { transport }, onChange: {})
        defer { project.end() }

        let wsID = "11111111-1111-1111-1111-111111111111"
        let newPane = "44444444-4444-4444-4444-444444444444"
        project.start(isActive: true)
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(#"{"t":"connected","gen":1,"socket":"test.sock"}"#.utf8))))
        let initial = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(wsID)","title":"dev","terminals":[]}]}"#
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(initial.utf8))))
        while project.status != .connected { try await Task.sleep(for: .milliseconds(5)) }

        let launched = Agent(
            terminalID: newPane, kind: "omp", title: "", status: .unknown,
            workspaceID: wsID, tabID: newPane, paneID: newPane,
            cwd: "/work", revision: 0, name: nil)
        project.registerPendingLaunchedAgent(launched, workspaceLabel: "dev")

        // Before the host loop sends an inventory snapshot containing the new surface,
        // both paneExists and openSurface must treat it as attachable rather than throwing .finished.
        #expect(try await project.paneExists(newPane) == true)
        let user = UUID()
        let surface = try await project.openSurface(newPane, user: user)
        #expect(surface.id == newPane)

        // An intermediate inventory snapshot that still lacks the new surface must not drop it.
        let stale = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(wsID)","title":"dev","last_activity_at":1001.0,"terminals":[]}]}"#
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(stale.utf8))))
        try await Task.sleep(for: .milliseconds(25))
        #expect(try await project.paneExists(newPane) == true)
        try project.require(surface, user: user)

        await project.release(surface, user: user)
    }

    @Test(.timeLimit(.minutes(1))) func undecodableGridFrameDoesNotSendDuplicateSettle() async throws {
        let link = RecordingCmuxTransport()
        let projection = CmuxConsoleProjection(
            host: Host(address: "MacBook", username: "dev", serverKind: .cmux),
            connect: { link },
            onChange: {})
        defer { projection.end() }

        let workspaceID = UUID().uuidString
        let surfaceID = UUID().uuidString
        let inventoryJSON: [String: Any] = [
            "groups": [],
            "workspaces": [[
                "id": workspaceID,
                "title": "dev",
                "terminals": [[
                    "id": surfaceID,
                    "title": "shell",
                    "is_ready": true,
                ]],
            ]],
        ]
        let inventory = try JSONDecoder().decode(
            CmuxInventory.self,
            from: JSONSerialization.data(withJSONObject: inventoryJSON))

        projection.start(isActive: true)
        link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "test.sock"))
        link.eventsPipe.continuation.yield(.inventory(generation: 1, inventory))
        while projection.status != .connected { try await Task.sleep(for: .milliseconds(5)) }

        let viewer = UUID()
        let surface = try await projection.openSurface(surfaceID, user: viewer)
        defer { Task { await projection.release(surface, user: viewer) } }
        let held = RecordingCmuxTransport.held(surfaceID)
        let settleCountBefore = await link.commands.map(\.1).filter {
            if case .settle = $0 { return true }
            return false
        }.count

        let badDelta = Data(#"{"t":"grid","gen":1,"surface":"\#(surfaceID)","attach":"\#(held.id)","seq":2,"delta":{"base_seq":1}}"#.utf8)
        let frame = CmuxGridFrame(generation: 1, attachment: held, sequence: 2, line: badDelta)
        link.eventsPipe.continuation.yield(.grid(frame))

        try await Task.sleep(for: .milliseconds(50))
        let settleCountAfter = await link.commands.map(\.1).filter {
            if case .settle = $0 { return true }
            return false
        }.count
        #expect(settleCountAfter == settleCountBefore)
    }

    @Test(.timeLimit(.minutes(1))) func cancelledHeelerSSHTransportConnectThrowsImmediately() async throws {
        let settings = SSHTransportSettings(
            host: "127.0.0.1",
            port: 1,
            username: "dev",
            credentials: .password("unused"),
            hostKeyPolicy: HostKeyPolicy(knownHosts: InMemoryKnownHostsStore()) { _ in false },
            socket: .absolutePath("/never/opened"))
        let task = Task {
            try await HeelerSSHTransport.connect(settings: settings)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test(.timeLimit(.minutes(1))) func fastEdgeDescriptorSetsNonBlockingAvoidsWriteStarvationAndClosesBeforeRelease() async throws {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let localFD = fds[0]
        let peerFD = fds[1]
        defer { _ = Darwin.close(peerFD) }

        let releaseCount = Mutex(0)
        let fdClosedBeforeRelease = Mutex(false)
        let descriptor = CmuxFastEdgeChannel.DescriptorBackend(fd: localFD) {
            let getfd = Darwin.fcntl(localFD, F_GETFD)
            let err = errno
            fdClosedBeforeRelease.withLock { $0 = (getfd == -1 && err == EBADF) }
            releaseCount.withLock { $0 += 1 }
        }
        try CmuxFastEdgeChannel.setNonBlocking(localFD)
        let backend = CmuxFastEdgeChannel.ManagedBackend.descriptor(descriptor)
        let readQueue = DispatchQueue(label: "test.fast-edge.read", qos: .userInitiated)
        let writeQueue = DispatchQueue(label: "test.fast-edge.write", qos: .userInitiated)

        await #expect(throws: TransportError.timedOut) {
            _ = try await CmuxFastEdgeChannel.receiveRaw(
                over: backend,
                queue: readQueue,
                until: ContinuousClock.now.advanced(by: .milliseconds(40)))
        }

        let blockedRead = Task {
            try await CmuxFastEdgeChannel.receiveRaw(
                over: backend,
                queue: readQueue,
                until: ContinuousClock.now.advanced(by: .seconds(5)))
        }
        try await Task.sleep(for: .milliseconds(30))

        let payload = Data("ping".utf8)
        try await CmuxFastEdgeChannel.sendRaw(
            payload,
            over: backend,
            queue: writeQueue,
            until: ContinuousClock.now.advanced(by: .milliseconds(500)))
        var peerBuf = [UInt8](repeating: 0, count: 16)
        #expect(Darwin.read(peerFD, &peerBuf, peerBuf.count) == payload.count)

        blockedRead.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await blockedRead.value
        }

        descriptor.close()
        descriptor.close()
        #expect(releaseCount.withLock { $0 } == 1)
        #expect(fdClosedBeforeRelease.withLock { $0 })
    }

    @Test(.timeLimit(.minutes(1))) func fastEdgeNetworkDialStaysOpenAfterReadyAndSurvivesShortReadTimeout() async throws {
        let serverQueue = DispatchQueue(label: "test.fast-edge.listener", qos: .userInitiated)
        let listener = try NWListener(using: .tcp, on: .any)
        let accepted = Mutex<NWConnection?>(nil)
        let readyPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard !settled.withLock({ let was = $0; $0 = true; return was }) else { return }
                    if let port = listener.port?.rawValue {
                        cont.resume(returning: port)
                    } else {
                        cont.resume(throwing: TransportError.sshUnreachable(detail: "Missing listener port"))
                    }
                case .failed(let error):
                    guard !settled.withLock({ let was = $0; $0 = true; return was }) else { return }
                    cont.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: serverQueue)
                accepted.withLock { $0 = conn }
            }
            listener.start(queue: serverQueue)
        }
        defer {
            listener.cancel()
            accepted.withLock { $0 }?.cancel()
        }

        let clientQueue = DispatchQueue(label: "test.fast-edge.client", qos: .userInitiated)
        let connection = try await CmuxFastEdgeChannel.openNWConnection(
            host: "127.0.0.1",
            port: readyPort,
            queue: clientQueue,
            until: ContinuousClock.now.advanced(by: .seconds(2)))
        let network = CmuxFastEdgeChannel.NetworkBackend(connection: connection)
        defer { network.close() }

        try await Task.sleep(for: .milliseconds(60))
        await #expect(throws: TransportError.timedOut) {
            _ = try await network.receive(until: ContinuousClock.now.advanced(by: .milliseconds(40)))
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while accepted.withLock({ $0 }) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let serverConn = try #require(accepted.withLock { $0 })
        let expected = Data("late-frame".utf8)
        serverConn.send(content: expected, completion: .idempotent)

        let received = try await network.receive(until: ContinuousClock.now.advanced(by: .seconds(2)))
        #expect(received == expected)

        // Sweep fresh connections across the 20 ms send-timeout boundary (19.4–20.6 ms
        // callback queue holds) so a losing timeout exiting Task.sleep after send succeeds
        // cannot cancel a healthy connection.
        var succeededAtBoundary = 0
        for holdMicroseconds in stride(from: 19_400, through: 20_600, by: 50) {
            accepted.withLock { $0 = nil }
            let trialQueue = DispatchQueue(label: "test.fast-edge.trial.\(holdMicroseconds)", qos: .userInitiated)
            let trialConn = try await CmuxFastEdgeChannel.openNWConnection(
                host: "127.0.0.1",
                port: readyPort,
                queue: trialQueue,
                until: ContinuousClock.now.advanced(by: .seconds(2)))
            let trialNetwork = CmuxFastEdgeChannel.NetworkBackend(connection: trialConn)
            defer { trialNetwork.close() }

            let acceptDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while accepted.withLock({ $0 }) == nil, ContinuousClock.now < acceptDeadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            let trialServer = try #require(accepted.withLock { $0 })
            defer { trialServer.cancel() }

            let start = ContinuousClock.now
            let sendDeadline = start.advanced(by: .milliseconds(20))
            let releaseAt = start.advanced(by: .microseconds(holdMicroseconds))
            trialQueue.async {
                while ContinuousClock.now < releaseAt {
                    usleep(50)
                }
            }

            let sendSucceeded: Bool
            do {
                try await trialNetwork.send(Data("boundary-\(holdMicroseconds)".utf8), until: sendDeadline)
                sendSucceeded = true
            } catch TransportError.timedOut {
                sendSucceeded = false
            }
            guard sendSucceeded else { continue }

            succeededAtBoundary += 1
            try await Task.sleep(for: .milliseconds(5))
            let probe = Data("alive-\(holdMicroseconds)".utf8)
            trialServer.send(content: probe, completion: .idempotent)
            let reply = try await trialNetwork.receive(until: ContinuousClock.now.advanced(by: .seconds(1)))
            #expect(reply == probe)
        }
        #expect(succeededAtBoundary > 0)
    }
}

final class AgentPromptPreviewCaptureTests: XCTestCase {
    @MainActor
    func testCaptureWrappedPromptInItsAgentRow() throws {
        let raw = "<USER_REQUEST> Yes build it all </USER_REQUEST> unlisted metadata"
        let wire = try JSONSerialization.data(withJSONObject: ["k": "prompt", "text": raw, "at": 1_796_150_000_000] as [String: Any])
        let message = try JSONDecoder().decode(CmuxAgentSummary.self, from: wire).listPreview(for: "agy")
        let member = AgentListMessageMember(cell: AgentListMessageCell(message), status: .working, name: "Canvas")
        XCTAssertEqual(member.message?.displayText, "You: Yes build it all")
        let agent = ConsoleAgent(hostID: UUID(), hostName: "MacBook", agent: Agent(
            terminalID: "preview", kind: "agy", title: "Canvas Physics Engine", status: .working,
            workspaceID: "w", tabID: "t", paneID: "p", cwd: "/work/Canvas", revision: 1),
            workspaceLabel: "Canvas Physics Engine", repositoryCheckout: nil)
        let view = AgentCardView(agent: agent, messageMember: member)
            .padding(16).frame(width: 466).background(Color(uiColor: .systemBackground))
            .environment(\.colorScheme, .dark)
        let host = UIHostingController(rootView: view)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let size = host.sizeThatFits(in: CGSize(width: 466, height: 300))
        let bounds = CGRect(origin: .zero, size: size)
        window.frame = bounds
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.frame = bounds
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "agents-prompt-preview"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
@Suite("AgentCardView compact three-line layout", .serialized)
struct AgentCardViewCompactLayoutTests {
    private func collectLabels(in window: UIWindow) -> [String] {
        var found: [String] = []
        var visited = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return }
            if let label = object.accessibilityLabel, !label.isEmpty { found.append(label) }
            if let value = object.accessibilityValue, !value.isEmpty { found.append(value) }
            if let elements = object.accessibilityElements {
                for case let child as NSObject in elements { visit(child) }
            } else {
                let count = object.accessibilityElementCount()
                if count > 0, count != NSNotFound {
                    for index in 0..<count {
                        if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) }
                    }
                }
            }
            (object as? UIView)?.subviews.forEach(visit)
        }
        visit(window)
        return found
    }

    @Test(arguments: [CGSize(width: 466, height: 678), CGSize(width: 390, height: 844)])
    func defaultRowShowsTitleTimestampWorkspaceGitStatusAndPreviewSimultaneously(size: CGSize) async throws {
        let twoDaysAgoMs = Int((Date().timeIntervalSince1970 - 172_850) * 1000)
        let raw = "<USER_REQUEST> Review README markdown </USER_REQUEST> metadata"
        let wire = try JSONSerialization.data(
            withJSONObject: ["k": "prompt", "text": raw, "at": twoDaysAgoMs] as [String: Any])
        let message = try JSONDecoder().decode(CmuxAgentSummary.self, from: wire).listPreview(for: "agy")
        let member = AgentListMessageMember(
            cell: AgentListMessageCell(message), status: .working, name: "Resume Review README Markdown")
        let agent = ConsoleAgent(
            hostID: UUID(),
            hostName: "MacBook",
            agent: Agent(
                terminalID: "term_1",
                kind: "agy",
                title: "Resume Review README Markdown",
                status: .working,
                workspaceID: "w1",
                tabID: "t1",
                paneID: "p1",
                cwd: "/work/Personal",
                revision: 1,
                terminalTitleStripped: "Resume Review README Markdown"),
            workspaceLabel: "Personal",
            repositoryCheckout: nil)
        let changes = ChangesBadge(totals: ChangesTotals(trackedFiles: 4, untrackedItems: 1, added: 324, removed: 46))

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)

        let threeLineView = AgentCardView(
            agent: agent,
            layout: .consoleDefault,
            sampleChanges: changes,
            lead: .row,
            messageMember: member)
            .padding(.horizontal, 16)
            .frame(width: size.width, alignment: .leading)
        let controller = UIHostingController(rootView: threeLineView)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        var labels: [String] = []
        for _ in 0..<100 {
            window.layoutIfNeeded()
            let current = collectLabels(in: window)
            if current.contains(where: { $0.contains("You: Review README markdown") }) {
                labels = current
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        let joined = labels.joined(separator: " | ")
        #expect(labels.contains(where: { $0.contains("Resume Review README Markdown") }), "Missing title: \(joined)")
        #expect(labels.contains(where: { $0 == "2d" || $0.contains("2d") }), "Missing timestamp: \(joined)")
        #expect(labels.contains(where: { $0.contains("Personal") }), "Missing workspace: \(joined)")
        #expect(labels.contains(where: { $0.contains("MacBook") }), "Missing host: \(joined)")
        #expect(labels.contains(where: { $0.contains("324") && $0.contains("46") }), "Missing git diff: \(joined)")
        #expect(labels.contains(where: { $0.contains("Working") }), "Missing status badge: \(joined)")
        #expect(labels.contains(where: { $0.contains("You: Review README markdown") }), "Missing preview: \(joined)")

        let threeLineSizing = UIHostingController(rootView: threeLineView.ignoresSafeArea())
        let threeLineSize = threeLineSizing.sizeThatFits(in: CGSize(width: size.width, height: 300))
        #expect(threeLineSize.width <= size.width + 1)
        #expect(threeLineSize.height <= 76)

        // Row without a message collapses cleanly to 2 lines (shorter than 3-line row).
        let twoLineView = AgentCardView(
            agent: agent,
            layout: .consoleDefault,
            sampleChanges: changes,
            lead: .row,
            messageMember: nil)
            .padding(.horizontal, 16)
            .frame(width: size.width, alignment: .leading)
        let twoLineController = UIHostingController(rootView: twoLineView.ignoresSafeArea())
        let twoLineSize = twoLineController.sizeThatFits(in: CGSize(width: size.width, height: 300))
        #expect(twoLineSize.height < threeLineSize.height)
    }

    @Test func customRowLayoutPreservesConfiguredLinesUnchanged() async throws {
        let customLayout = AgentRowLayout(
            rows: [[.init(.terminalTitleStripped)], [.init(.directory)], [.init(.path)]],
            trailing: [[.init(.statusBadge)], [.init(.host)], []])
        let agent = ConsoleAgent(
            hostID: UUID(),
            hostName: "MacBook",
            agent: Agent(
                terminalID: "term_custom",
                kind: "claude",
                title: "Custom Row",
                status: .blocked,
                workspaceID: "w1",
                tabID: "t1",
                paneID: "p1",
                cwd: "/work/alpha/sub",
                revision: 1,
                terminalTitleStripped: "Custom Row"),
            workspaceLabel: "IgnoredSpace",
            repositoryCheckout: nil)
        let presentation = AgentCardPresentation(agent: agent, layout: customLayout, leadsWithMark: true)
        let lines = AgentCardLines(
            presentation: presentation, headingTakesTitle: false, showsHost: true, showsTotals: false,
            showsStatusBadge: true)
        #expect(lines.hasSeveralDetailRows)
        #expect(lines.title == [.statusBadge])
        #expect(lines.details.count == 2)
        #expect(lines.details[0].leading.map(\.text) == ["sub"])
        #expect(lines.details[0].trailing == [.host])
        #expect(lines.details[1].leading.map(\.text) == ["/work/alpha/sub"])

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let controller = UIHostingController(
            rootView: AgentCardView(agent: agent, layout: customLayout, lead: .row)
                .padding(.horizontal, 16)
                .frame(width: 390, alignment: .leading))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        var labels: [String] = []
        for _ in 0..<100 {
            window.layoutIfNeeded()
            let current = collectLabels(in: window)
            if current.contains(where: { $0.contains("/work/alpha/sub") }) {
                labels = current
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(labels.contains(where: { $0.contains("Blocked") }))
        #expect(labels.contains(where: { $0.contains("/work/alpha/sub") }))
        #expect(!labels.contains(where: { $0.contains("IgnoredSpace") }))
    }

    @Test(.timeLimit(.minutes(1))) func cmuxInventoryPopulatesRepositoryCheckoutAndConfiguredFieldsRenderRepoFolderAndMessage() async throws {
        let workspaceID = UUID().uuidString
        let repoPane = UUID().uuidString
        let nonGitPane = UUID().uuidString
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let json: [String: Any] = [
            "groups": [],
            "workspaces": [[
                "id": workspaceID,
                "window_id": UUID().uuidString,
                "title": "Backend",
                "current_directory": "/work/widget-api",
                "is_selected": true,
                "is_pinned": false,
                "unread_count": 0,
                "has_unread": false,
                "terminals": [
                    [
                        "id": repoPane,
                        "title": "Fix API handler",
                        "current_directory": "/work/widget-api/Sources/Server",
                        "is_focused": true,
                        "is_ready": true,
                        "agent_source": "claude_code",
                        "agent_state": "Running",
                        "repo_name": "widget-api",
                        "repo_root": "/work/widget-api",
                        "checkout_path": "/work/widget-api",
                        "is_linked_worktree": false,
                        "summary": ["k": "said", "text": "Patched handler.", "at": nowMs],
                    ],
                    [
                        "id": nonGitPane,
                        "title": "Draft notes",
                        "current_directory": "/work/scratch/drafts",
                        "is_focused": false,
                        "is_ready": true,
                        "agent_source": "codex",
                        "agent_state": "Idle",
                        "summary": ["k": "said", "text": "Waiting for input.", "at": nowMs - 10_000],
                    ],
                ],
            ]],
        ]
        let inventory = try JSONDecoder().decode(CmuxInventory.self, from: JSONSerialization.data(withJSONObject: json))
        let host = Host(name: "MacBook", address: "MacBook", username: "dev", serverKind: .cmux)
        let link = RecordingCmuxTransport()
        let projection = CmuxConsoleProjection(host: host, connect: { link }, onChange: {})
        let store = ConsoleStore(makeProjection: { _ in projection })
        store.setHosts([host])
        defer {
            store.setHosts([])
            projection.end()
        }
        projection.start(isActive: true)
        link.eventsPipe.continuation.yield(.connected(generation: 1, socket: "fixture"))
        while projection.generation != 1 { try await Task.sleep(for: .milliseconds(5)) }
        link.eventsPipe.continuation.yield(.inventory(generation: 1, inventory))
        while projection.isAwaitingSnapshot { try await Task.sleep(for: .milliseconds(5)) }

        let repoAgent = try #require(projection.agentsByPane[repoPane])
        #expect(repoAgent.repositoryCheckout == RepositoryCheckout(
            repoKey: "/work/widget-api",
            repoName: "widget-api",
            repoRoot: "/work/widget-api",
            checkoutPath: "/work/widget-api",
            isLinkedWorktree: false))

        let nonGitAgent = try #require(projection.agentsByPane[nonGitPane])
        #expect(nonGitAgent.repositoryCheckout == nil)

        // Agent List Fields layout controls every field rendered (including repo, folder, status badge, and last message).
        let configuredLayout = AgentRowLayout(
            rows: [
                [.init(.terminalTitleStripped)],
                [.init(.workspace), .init(.repo), .init(.folder)],
            ],
            trailing: [
                [.init(.host)],
                [.init(.changes), .init(.statusBadge)],
                [],
            ])
        let changes = ChangesBadge(totals: ChangesTotals(trackedFiles: 2, untrackedItems: 0, added: 18, removed: 4))
        let size = CGSize(width: 466, height: 678)
        let view = VStack(alignment: .leading, spacing: 8) {
            AgentCardView(
                agent: repoAgent, layout: configuredLayout, sampleChanges: changes, lead: .row,
                messageMember: store.listMessageMember(for: repoAgent))
            AgentCardView(
                agent: nonGitAgent, layout: configuredLayout, lead: .row,
                messageMember: store.listMessageMember(for: nonGitAgent))
        }
        .padding(.horizontal, 16)
        .frame(width: size.width, alignment: .leading)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        var labels: [String] = []
        for _ in 0..<100 {
            window.layoutIfNeeded()
            let current = collectLabels(in: window)
            if current.contains(where: { $0.contains("widget-api") })
                && current.contains(where: { $0.contains("drafts") }) {
                labels = current
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let joined = labels.joined(separator: " | ")
        #expect(labels.contains(where: { $0.contains("Backend") }), "Missing workspace: \(joined)")
        #expect(labels.contains(where: { $0.contains("widget-api") }), "Missing repo: \(joined)")
        #expect(labels.contains(where: { $0.contains("Server") }), "Missing repo folder: \(joined)")
        #expect(labels.contains(where: { $0.contains("drafts") }), "Missing non-git folder: \(joined)")
        #expect(labels.contains(where: { $0.contains("MacBook") }), "Missing host: \(joined)")
        #expect(labels.contains(where: { $0.contains("Working") }), "Missing status badge: \(joined)")
        #expect(labels.contains(where: { $0.contains("Patched handler.") }), "Missing summary: \(joined)")
    }

    @Test func workingStatusBadgeOnDetailRowDoesNotInflateCardHeight() async throws {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let wire = try JSONSerialization.data(
            withJSONObject: ["k": "said", "text": "T3 Phase 2: v-deslop PASS, v-chaos PASS", "at": nowMs] as [String: Any])
        let message = try JSONDecoder().decode(CmuxAgentSummary.self, from: wire).listPreview(for: "agy")
        let member = AgentListMessageMember(
            cell: AgentListMessageCell(message), status: .working, name: "invoicing")
        let agent = ConsoleAgent(
            hostID: UUID(),
            hostName: "Dunkin",
            agent: Agent(
                terminalID: "term_badge",
                kind: "agy",
                title: "invoicing",
                status: .working,
                workspaceID: "w1",
                tabID: "t1",
                paneID: "p1",
                cwd: "/work/raw-parts",
                revision: 1,
                terminalTitleStripped: "invoicing"),
            workspaceLabel: "Rush",
            repositoryCheckout: RepositoryCheckout(
                repoKey: "/work/raw-parts/.git",
                repoName: "raw-parts",
                repoRoot: "/work/raw-parts",
                checkoutPath: "/work/raw-parts",
                isLinkedWorktree: false))

        let layoutWithBadge = AgentRowLayout(
            rows: [[.init(.terminalTitleStripped)], [.init(.workspace), .init(.repo)]],
            trailing: [[.init(.host)], [.init(.statusBadge)], []])
        let layoutWithoutBadge = AgentRowLayout(
            rows: [[.init(.terminalTitleStripped)], [.init(.workspace), .init(.repo)]],
            trailing: [[.init(.host)], [], []])
        let swimlane = AgentSwimlaneBadgeSummary(isSwarm: false, runningCount: 3, totalCount: 3)

        let width: CGFloat = 434
        let baselineCard = AgentCardView(
            agent: agent,
            layout: layoutWithoutBadge,
            lead: .row,
            messageMember: member)
            .frame(width: width, alignment: .leading)
        let badgeCard = AgentCardView(
            agent: agent,
            layout: layoutWithBadge,
            lead: .row,
            messageMember: member,
            swimlaneBadge: swimlane)
            .frame(width: width, alignment: .leading)

        let baselineHeight = UIHostingController(rootView: baselineCard.ignoresSafeArea())
            .sizeThatFits(in: CGSize(width: width, height: 300)).height
        let badgeHeight = UIHostingController(rootView: badgeCard.ignoresSafeArea())
            .sizeThatFits(in: CGSize(width: width, height: 300)).height

        // Center-aligned detail row keeps the status/swimlane capsules aligned
        // with the repo line instead of dropping below its baseline (+10pt).
        #expect(badgeHeight <= baselineHeight + 4, "badgeHeight=\(badgeHeight) baselineHeight=\(baselineHeight)")
        #expect(badgeHeight <= 74, "badgeHeight=\(badgeHeight)")
    }

    @Test func consoleViewAgentRowsKeepTightVerticalInsetsAndHideSeparators() async throws {
        func measureList<V: View>(@ViewBuilder _ makeList: () -> V) async throws -> (CGFloat, Bool) {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previousKey = scene.keyWindow
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
            let controller = UIHostingController(rootView: makeList())
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                previousKey?.makeKey()
            }
            func firstCollectionCell(in view: UIView) -> UICollectionViewCell? {
                if let cell = view as? UICollectionViewCell, cell.bounds.height > 10 { return cell }
                for sub in view.subviews {
                    if let found = firstCollectionCell(in: sub) { return found }
                }
                return nil
            }
            func hasVisibleSeparator(in view: UIView) -> Bool {
                let typeName = String(describing: type(of: view))
                if typeName.contains("Separator"), !view.isHidden, view.alpha > 0.01, view.bounds.width > 50 {
                    return true
                }
                return view.subviews.contains(where: hasVisibleSeparator)
            }
            var cellHeight: CGFloat = 0
            for _ in 0..<100 {
                window.layoutIfNeeded()
                if let cell = firstCollectionCell(in: window) {
                    cellHeight = cell.bounds.height
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return (cellHeight, hasVisibleSeparator(in: window))
        }

        func measureConsole(mode: ConsoleListPresentationMode) async throws -> (CGFloat, Bool) {
            let defaults = DemoScreenshotFixture.makeDefaults()
            let composition = DemoScreenshotComposition.make()
            composition.console.setHosts(composition.hosts.hosts)
            defer { composition.console.setHosts([]) }
            await composition.console.resume()
            for _ in 0..<100 where composition.console.agents.isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!composition.console.agents.isEmpty)
            let presentation = ConsoleListPresentationStore(defaults: defaults)
            presentation.select(mode)
            let terminal = TerminalSettings(
                themes: composition.terminalThemes,
                zoom: composition.terminalZoom,
                fonts: composition.terminalFonts,
                snippets: composition.snippets)
            let view = ConsoleView(
                hosts: composition.hosts,
                console: composition.console,
                terminal: terminal,
                inputMode: composition.inputMode,
                detailSurface: composition.detailSurface,
                appearance: composition.appearance,
                pushRegistration: composition.pushRegistration,
                notificationPreferences: composition.notificationPreferences,
                notificationRouter: composition.notificationRouter,
                bannerStore: composition.bannerStore,
                liveActivities: composition.liveActivities,
                activity: composition.activity,
                listPresentation: presentation)
                .defaultAppStorage(defaults)
                .transaction { $0.disablesAnimations = true }
            return try await measureList { view }
        }

        let rFlat = try await measureConsole(mode: .flat)
        let rGrouped = try await measureConsole(mode: .grouped)
        let rWorkspace = try await measureConsole(mode: .byWorkspace)
        // Before the fix, EquatableView/KeyedContent swallowed ListRowVerticalInsets
        // and .listRowSeparator(.hidden), inflating 2-line rows to ~76pt with visible rules.
        #expect(rFlat.0 > 30 && rFlat.0 <= 62, "flat cellHeight=\(rFlat.0)")
        #expect(!rFlat.1, "flat should hide separators")
        #expect(rGrouped.0 > 30 && rGrouped.0 <= 62, "grouped cellHeight=\(rGrouped.0)")
        #expect(!rGrouped.1, "grouped should hide separators")
        #expect(rWorkspace.0 > 30, "workspace cellHeight=\(rWorkspace.0)")
        #expect(!rWorkspace.1, "workspace should hide separators")
    }

    @Test func singleAgentChangeRebuildsOnlyChangedRowInConsoleView() async throws {
        let defaults = DemoScreenshotFixture.makeDefaults()
        let composition = DemoScreenshotComposition.make()
        composition.console.setHosts(composition.hosts.hosts)
        defer { composition.console.setHosts([]) }
        await composition.console.resume()
        for _ in 0..<100 where composition.console.agents.count < 5 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(composition.console.agents.count >= 5)

        let presentation = ConsoleListPresentationStore(defaults: defaults)
        presentation.select(.flat)
        let terminal = TerminalSettings(
            themes: composition.terminalThemes,
            zoom: composition.terminalZoom,
            fonts: composition.terminalFonts,
            snippets: composition.snippets)
        let view = ConsoleView(
            hosts: composition.hosts,
            console: composition.console,
            terminal: terminal,
            inputMode: composition.inputMode,
            detailSurface: composition.detailSurface,
            appearance: composition.appearance,
            pushRegistration: composition.pushRegistration,
            notificationPreferences: composition.notificationPreferences,
            notificationRouter: composition.notificationRouter,
            bannerStore: composition.bannerStore,
            liveActivities: composition.liveActivities,
            activity: composition.activity,
            listPresentation: presentation)
            .defaultAppStorage(defaults)
            .transaction { $0.disablesAnimations = true }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer {
            PerfTrace.testCountObserver = nil
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        var counts: [String: Int] = [:]
        PerfTrace.testCountObserver = { name, amount in
            counts[String(describing: name), default: 0] += amount
        }

        // Wait until the Agents list has mounted its initial rows and settled
        // (including initial onGeometryChange / rowChanges layout passes), then reset.
        for _ in 0..<100 where counts["ConsoleView.agentRow", default: 0] < 5 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(counts["ConsoleView.agentRow", default: 0] >= 5)
        var quietTicks = 0
        var lastTotal = counts["ConsoleView.agentRow", default: 0] + counts["AgentCardView.body", default: 0]
        for _ in 0..<50 where quietTicks < 8 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            let total = counts["ConsoleView.agentRow", default: 0] + counts["AgentCardView.body", default: 0]
            if total == lastTotal {
                quietTicks += 1
            } else {
                lastTotal = total
                quietTicks = 0
            }
        }
        counts.removeAll()

        // Flip unread state on exactly 1 of N agents so the mutation is never a no-op.
        let target = try #require(composition.console.agents.last)
        if composition.console.unread.isUnread(target.id) {
            composition.console.unread.markRead(target.id)
        } else {
            composition.console.unread.markUnread(target.id)
        }
        for _ in 0..<100 where counts["AgentCardView.body", default: 0] == 0 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        for _ in 0..<5 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }

        let contentCount = counts["ConsoleView.content", default: 0]
        let agentRowCount = counts["ConsoleView.agentRow", default: 0]
        let ctxMenuCount = counts["ConsoleRowContextMenu.body", default: 0]
        let cardBodyCount = counts["AgentCardView.body", default: 0]
        #expect(contentCount >= 1, "counts=\(counts)")
        #expect(agentRowCount == 1, "agentRow=\(agentRowCount) counts=\(counts)")
        #expect(ctxMenuCount == 1, "ctxMenu=\(ctxMenuCount) counts=\(counts)")
        #expect(cardBodyCount == 1, "cardBody=\(cardBodyCount) counts=\(counts)")
    }

    @Test(.timeLimit(.minutes(1))) func revalidateProbesConnectedCmuxLinkAndImmediatelyRedialsDeadSockets() async throws {
        let first = RecordingCmuxTransport()
        let second = RecordingCmuxTransport()
        let dialBox = Mutex([first, second])
        let dialCount = Mutex(0)
        let host = Host(name: "MacBook", address: "MacBook", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(
            host: host,
            connect: {
                dialCount.withLock { $0 += 1 }
                return dialBox.withLock { $0.removeFirst() }
            },
            revalidationProbeTimeout: .milliseconds(100),
            onChange: {})
        defer { project.end() }

        project.start(isActive: true)
        for event in [#"{"t":"connected","gen":1,"socket":"test.sock"}"#,
                      #"{"t":"inventory","gen":1,"groups":[],"workspaces":[]}"#] {
            first.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(event.utf8))))
        }
        while project.status != .connected { try await Task.sleep(for: .milliseconds(5)) }

        // Live link stays connected after revalidate probe succeeds.
        await project.revalidate()
        while await first.probeCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(25))
        #expect(dialCount.withLock { $0 } == 1)
        #expect(project.status == .connected)

        // Dead link triggers immediate abandon + redial on revalidate.
        await first.setProbeOutcome(false)
        await project.revalidate()
        while dialCount.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(5)) }
        while await first.abandonCount < 1 { try await Task.sleep(for: .milliseconds(5)) }
        for event in [#"{"t":"connected","gen":2,"socket":"test.sock"}"#,
                      #"{"t":"inventory","gen":2,"groups":[],"workspaces":[]}"#] {
            second.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(event.utf8))))
        }
        while project.generation != 2 || project.status != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(project.status == .connected)
    }

    @Test(.timeLimit(.minutes(1))) func sessionEventRevisionIsScopedPerPaneAndIgnoresWorkspaceActivityTicks() async throws {
        let transport = RecordingCmuxTransport()
        let host = Host(name: "MacBook", address: "MacBook", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(host: host, connect: { transport }, onChange: {})
        defer { project.end() }

        let wsID = "11111111-1111-1111-1111-111111111111"
        let paneA = "22222222-2222-2222-2222-222222222222"
        let paneB = "33333333-3333-3333-3333-333333333333"
        project.start(isActive: true)
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(#"{"t":"connected","gen":1,"socket":"test.sock"}"#.utf8))))

        let initial = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(wsID)","title":"dev","last_activity_at":1000.0,"terminals":[{"id":"\#(paneA)","title":"claude","is_ready":true,"agent_source":"claude","agent_state":"working","foreground_pid":101,"foreground_executable":"claude","tty":"/dev/ttys001","cwd":"/work"},{"id":"\#(paneB)","title":"omp","is_ready":true,"agent_source":"omp","agent_state":"working","foreground_pid":202,"foreground_executable":"omp","tty":"/dev/ttys002","cwd":"/work"}]}]}"#
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(initial.utf8))))
        while project.status != .connected { try await Task.sleep(for: .milliseconds(5)) }

        let initialSidebar = project.sidebarRevision
        let initialRevA = project.sessionEventRevision(of: paneA)
        let initialRevB = project.sessionEventRevision(of: paneB)

        // 1. Workspace last_activity_at + output_at_ms tick stays on the fast path (sidebarRevision & sessionEventRevision unchanged).
        let activityTick = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(wsID)","title":"dev","last_activity_at":1001.0,"terminals":[{"id":"\#(paneA)","title":"claude","is_ready":true,"agent_source":"claude","agent_state":"working","foreground_pid":101,"foreground_executable":"claude","tty":"/dev/ttys001","cwd":"/work","output_at_ms":1001000},{"id":"\#(paneB)","title":"omp","is_ready":true,"agent_source":"omp","agent_state":"working","foreground_pid":202,"foreground_executable":"omp","tty":"/dev/ttys002","cwd":"/work","output_at_ms":1001000}]}]}"#
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(activityTick.utf8))))
        while project.summaryCells[paneA]?.outputAt != 1_001_000 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(project.sidebarRevision == initialSidebar)
        #expect(project.sessionEventRevision(of: paneA) == initialRevA)
        #expect(project.sessionEventRevision(of: paneB) == initialRevB)

        // 2. Pane B changes foreground_pid (new agent session): sidebarRevision & paneB advance, paneA does NOT wake.
        let paneBRestart = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(wsID)","title":"dev","last_activity_at":1002.0,"terminals":[{"id":"\#(paneA)","title":"claude","is_ready":true,"agent_source":"claude","agent_state":"working","foreground_pid":101,"foreground_executable":"claude","tty":"/dev/ttys001","cwd":"/work"},{"id":"\#(paneB)","title":"omp","is_ready":true,"agent_source":"omp","agent_state":"idle","foreground_pid":303,"foreground_executable":"omp","tty":"/dev/ttys002","cwd":"/work"}]}]}"#
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(paneBRestart.utf8))))
        while project.sidebarRevision == initialSidebar { try await Task.sleep(for: .milliseconds(5)) }
        #expect(project.sessionEventRevision(of: paneA) == initialRevA)
        #expect(project.sessionEventRevision(of: paneB) > initialRevB)
    }

    @Test(.timeLimit(.minutes(1))) func cmuxSupportsNativeConversationTitleRenameAndInvalidatesTokenOnProcessChange() async throws {
        let transport = RecordingCmuxTransport()
        let host = Host(name: "MacBook", address: "MacBook", username: "dev", serverKind: .cmux)
        let project = CmuxConsoleProjection(host: host, connect: { transport }, onChange: {})
        defer { project.end() }

        #expect(HostCapabilities(serverKind: .cmux).renamesConversationTitles)

        let wsID = "11111111-1111-1111-1111-111111111111"
        let paneID = "22222222-2222-2222-2222-222222222222"
        project.start(isActive: true)
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(#"{"t":"connected","gen":1,"socket":"test.sock"}"#.utf8))))
        let initial = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(wsID)","title":"dev","terminals":[{"id":"\#(paneID)","title":"Original title","is_ready":true,"agent_source":"claude","agent_state":"idle","foreground_pid":101,"foreground_executable":"claude","tty":"/dev/ttys001","cwd":"/work"}]}]}"#
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(initial.utf8))))
        while project.status != .connected { try await Task.sleep(for: .milliseconds(5)) }

        let token1 = try #require(project.titleRenameSessionToken(paneID: paneID))
        let agentInfo = try await project.titleRenameAgentInfo(paneID: paneID)
        #expect(agentInfo.paneID == paneID)
        #expect(agentInfo.kind == "claude")
        #expect(agentInfo.title == "Original title")

        // ConsoleStore offers Rename and creates a seeded AgentTitleRenameStore on cmux.
        let store = ConsoleStore(makeProjection: { _ in project })
        store.setHosts([host])
        defer { store.setHosts([]) }
        let consoleAgent = try #require(project.agentsByPane[paneID])
        #expect(store.offersTitleRename(for: consoleAgent))
        let renameStore = try #require(store.titleRenameStore(for: consoleAgent))
        #expect(renameStore.input == "Original title")

        // Changing foreground PID produces a new session token so queued renames never target a restarted process.
        let restarted = #"{"t":"inventory","gen":1,"groups":[],"workspaces":[{"id":"\#(wsID)","title":"dev","terminals":[{"id":"\#(paneID)","title":"Original title","is_ready":true,"agent_source":"claude","agent_state":"idle","foreground_pid":202,"foreground_executable":"claude","tty":"/dev/ttys001","cwd":"/work"}]}]}"#
        transport.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(restarted.utf8))))
        while project.titleRenameSessionToken(paneID: paneID) == token1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let token2 = try #require(project.titleRenameSessionToken(paneID: paneID))
        #expect(token2 != token1)
    }
}
