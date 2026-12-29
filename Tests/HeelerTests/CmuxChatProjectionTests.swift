import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Heeler

@MainActor
private func waitForProjection(
    _ description: String, interval: Duration = .milliseconds(5), sourceLocation: SourceLocation = #_sourceLocation,
    until ready: @MainActor () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(5)
    var observed = await ready()
    while !observed, clock.now < deadline {
        try await clock.sleep(until: min(clock.now + interval, deadline))
        observed = await ready()
    }
    try #require(observed, "Timed out waiting for \(description)", sourceLocation: sourceLocation)
}

@MainActor
struct CmuxChatProjectionTests {
    @MainActor private struct Fixture {
        let host = Host(address: "test-mac", username: "dev", serverKind: .cmux)
        let pane = UUID().uuidString
        let workspace = UUID().uuidString
        let link = RecordingCmuxTransport()

        func inventory(_ generation: Int = 1) throws {
            try emit(#"{"t":"connected","gen":\#(generation),"socket":"fixture.sock"}"#)
            try list(generation)
        }

        func list(_ generation: Int, foreground: Int = 42, program: String = "omp",
                  state: String = "blocked", title: String = "Build") throws {
            try emit(#"{"t":"inventory","gen":\#(generation),"workspaces":[{"id":"\#(workspace)","title":"\#(title)","terminals":[{"id":"\#(pane)","agent_source":"\#(program)","agent_state":"\#(state)","tty":"ttys013","foreground_pid":\#(foreground),"current_directory":"/work"}]}],"groups":[]}"#)
        }

        func emit(_ json: String) throws {
            link.eventsPipe.continuation.yield(try #require(CmuxEvent(line: Data(json.utf8))))
        }

        var held: CmuxAttachment { RecordingCmuxTransport.held(pane) }

        /// Paints `text` for every attach and settle from now on, as the loop does.
        func answerAttaches(_ text: String = "ready", generation: Int = 1) async {
            await link.paint { [pane] sequence in
                Self.grid(of: pane, showing: text, sequence: sequence, generation: generation)
            }
        }

        /// As the loop sends one: `anchor` is "viewport" where cmux did not say
        /// it read the live screen.
        nonisolated static func grid(
            of pane: String, showing text: String, sequence: Int, anchor: String = "screen",
            bracketedPaste: Bool = true, generation: Int = 1
        ) -> CmuxEvent? {
            let line = #"{"t":"grid","gen":\#(generation),"surface_id":"\#(pane)","attachment":"held","seq":\#(sequence),"grid":{"anchor":"\#(anchor)","format":"cmux.render-grid.v1","columns":80,"rows":24,"modes":[{"code":2004,"on":\#(bracketedPaste)}],"row_spans":[{"row":0,"column":0,"text":"\#(text)"}]}}"#
            return CmuxEvent(line: Data(line.utf8))
        }

        /// What reached the terminal, without the attaches around it.
        func typed() async -> [CmuxCommand] {
            await link.commands.map(\.1).filter {
                switch $0 {
                case .input, .key: true
                default: false
                }
            }
        }

        func connect(deadline: Duration = .seconds(2)) async throws -> CmuxConsoleProjection {
            let projection = CmuxConsoleProjection(host: host, connect: { [link] in link }, chatDeadline: deadline, onChange: {})
            projection.start(isActive: true)
            try inventory()
            try await waitForProjection("the first inventory") { !projection.isAwaitingSnapshot }
            return projection
        }

        func openTerminal(on projection: CmuxConsoleProjection) async throws -> (TerminalAttachSession, Task<Void, any Error>) {
            let (opened, feed) = AsyncStream.makeStream(of: TerminalAttachSession.self)
            let handler = TerminalSessionHandler { session in
                feed.yield(session)
                for try await _ in session.output {}
            }
            let runner = projection.terminalRunner()
            let request = TerminalAttachRequest(target: .terminal(pane), cols: 80, rows: 24)
            let run = Task {
                defer { feed.finish() }
                try await AsyncDeadline.run(for: .seconds(10)) { try await runner(request, handler) }
            }
            var sessions = opened.makeAsyncIterator()
            let first = await sessions.next()
            return (try #require(first, "The terminal runner ended before handing off its session"), run)
        }

        func seed(start: String) async {
            await link.files.setProcessEnvironment(["CMUX_SURFACE_ID": pane], forProcess: 42, name: "omp", start: start)
        }
    }

    @Test(.timeLimit(.minutes(1))) func theWriteTurnReadsTheClaudeRunFromCurrentInventory() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        try f.list(1, program: "claude", state: "working")
        try await waitForProjection("Claude’s first foreground run") { p.claudeRuns[f.pane] != nil }
        let previous = try #require(p.claudeRuns[f.pane]?.id)
        await f.answerAttaches()
        let lease = try await p.openChat(f.pane)
        await f.link.files.setProcessEnvironment(["CMUX_SURFACE_ID": f.pane], forProcess: 42, name: "claude", start: "one")
        let read = try await lease.read()
        #expect(read.screen.claudeRun == previous)

        try f.list(1, foreground: 99, program: "claude", state: "working")
        try await waitForProjection("the intervening Claude PID") { p.claudeRuns[f.pane]?.pid == 99 }
        try f.list(1, program: "claude", state: "working")
        try await waitForProjection("the returning Claude PID") { p.claudeRuns[f.pane]?.pid == 42 }
        let current = try #require(p.claudeRuns[f.pane]?.id)
        #expect(current != previous)
        await #expect(throws: CmuxChatTyping.ScreenChanged.self) {
            _ = try await lease.writeUnlessTyped(.keys(["1"]), read.localWrites) { sight in
                #expect(sight.foreground == read.foreground)
                #expect(sight.screen.rows == read.screen.rows)
                #expect(sight.screen.claudeRun == current)
                guard sight.screen.claudeRun == previous else { throw CmuxChatTyping.ScreenChanged() }
            }
        }
        #expect(await f.typed().isEmpty)
        await lease.close()
    }

    @Test(.timeLimit(.minutes(1))) func chatSharesOneWriterAndRereadsTheProcessAfterAcknowledgedPaste() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        let cards = try #require(p.checkedChatTyping(at: f.pane) as? CmuxChatTyping)
        let send = p.checkedComposerSend(for: f.pane, keepingTo: TerminalCorePin(joined: p.inventoryCore), live: { p })
        #expect(cards === (send as? CmuxComposerSend)?.typing)
        await f.answerAttaches()
        let lease = try await p.openChat(f.pane)
        let first = try await lease.read()
        #expect(first.holder.pid == 42 && first.bracketedPaste)
        #expect(!first.blocked)
        #expect(try await lease.write(.paste("one\ntwo")) == .sent)
        await f.seed(start: "two")
        let second = try await lease.read()
        #expect(second.holder.connectionID == first.holder.connectionID)
        #expect(second.holder.start != first.holder.start)
        let samples = await f.link.files.processReadRequests
        #expect(samples.count >= 2)
        #expect(samples.allSatisfy { $0.darwinForegroundTTY == "ttys013" })
        try await lease.settle()
        #expect(await f.typed() == [.input(f.held, text: "one\ntwo", paste: true)])
        #expect(await f.link.commands.last?.1 == .settle(f.held))
        await lease.close()
        let state = p.chatInputStates[f.pane]
        try f.inventory(2)
        try await waitForProjection("inventory from the second connection") { p.generation == 2 && !p.isAwaitingSnapshot }
        #expect(cards !== (p.checkedChatTyping(at: f.pane) as? CmuxChatTyping))
        #expect(state === p.chatInputStates[f.pane])
        // A Composer's sender follows the reconnect (below); a typing taken before it does not.
        let stale = await cards.send("stale", route: .terminal, attach: nil)
        guard case .failed = stale else {
            Issue.record("A typing from before the reconnect sent: \(stale)")
            return
        }
        #expect(await f.typed() == [.input(f.held, text: "one\ntwo", paste: true)])
    }

    @Test(.timeLimit(.minutes(1))) func aRetainedCardsRetrySettlesUncertainInputOnTheCurrentConnection() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        let io = p.chatScreenIO(f.pane)
        _ = try await io.readScreen()
        await f.link.script { command in
            if case .input = command { throw CmuxFailure.deliveryUnknown }
        }
        let write = try #require(io.writeAnswer)
        await #expect(throws: CmuxFailure.deliveryUnknown) { _ = try await write(.paste("answer"), { _ in true }, nil) }
        await f.link.script(nil)
        await f.answerAttaches(generation: 2)
        try f.inventory(2)
        try await waitForProjection("the second connection") { p.generation == 2 && !p.isAwaitingSnapshot }
        let prepare = try #require(io.prepareAnswerRetry)
        try await prepare()
        #expect(await f.link.commands.contains { $0.0 == 2 && $0.1 == .settle(f.held) })
        #expect(await f.typed() == [.input(f.held, text: "answer", paste: true)])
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
        #expect(try await lease.write(.paste("queued")) == .queued)
        await f.link.setReply(CmuxReply())
        await f.link.script { _ in throw CmuxFailure.notConnected }
        await #expect(throws: TerminalAttachInputError.sessionEnded) { try await lease.write(.keys(["enter"])) }
        await f.link.script(nil)
        await lease.close()
        await f.link.script { _ in try await Task.sleep(for: .seconds(3)) }
        await #expect(throws: AsyncDeadlineError.timedOut) { try await p.openChat(f.pane) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["foreground", "coalesced foreground", "connection", "host idle", "host done", "same process", "hidden"])
    func theListAndChatSwitcherUseTheDialogOnlyForTheSameProcess(change: String) async throws {
        let f = Fixture()
        let console = ConsoleStore(prefetchesProcessBoundChats: false, connectCmux: { _, _ in f.link })
        console.setHosts([f.host])
        try f.emit(#"{"t":"connected","gen":1,"socket":"fixture.sock"}"#)
        try f.list(1, program: "claude", state: "working")
        await console.reactivate()
        defer { console.setHosts([]) }
        try await waitForProjection("the first listed agent") { !console.agents.isEmpty }
        let agent = try #require(console.agents.first)
        let chat = try #require(console.chatStore(for: agent, program: .claude))
        let publish = try #require(chat.blocked.onVisibleClaudeDialogChange)
        await f.link.files.setProcessEnvironment(["CMUX_SURFACE_ID": f.pane], forProcess: 42, name: "claude", start: "one")
        await f.answerAttaches()
        let screen = try await console.readAgentScreen(f.pane, on: f.host.id)
        let run = try #require(screen.claudeRun)
        let commands = await f.link.commands.count
        func waitForDisplay(_ status: AgentStatus, renamed: Bool = false) async throws {
            try await waitForProjection("the Chat display to publish the expected status and workspace") {
                guard let row = console.chatDisplayAgents.first else { return false }
                return row.agent.status == status && (!renamed || row.workspaceLabel == "Updated")
            }
        }
        publish(run)
        try await waitForDisplay(.blocked)
        #expect(console.chatDisplayAgents.first?.agent.status == .blocked)
        let chips = TerminalAgentSwitcherItem.items(for: console.switcherAgents, pins: console.pins) { _ in .heelerDefault }
        #expect(chips.first?.status == .blocked)
        #expect(console.agents.first?.agent.status == .working)
        #expect(chat.agent.status == .working)
        switch change {
        case "foreground":
            try f.list(1, foreground: 99, program: "claude", state: "working")
            try f.list(1, foreground: 42, program: "claude", state: "working", title: "Updated")
        case "coalesced foreground":
            // The session delivered only the newest inventory; the PID was 99
            // in the one it replaced. The list must drop the old run at once.
            let json = #"{"t":"inventory","gen":1,"workspaces":[{"id":"\#(f.workspace)","title":"Updated","terminals":[{"id":"\#(f.pane)","agent_source":"claude","agent_state":"working","foreground_pid":42}]}],"groups":[]}"#
            let previous = json.replacingOccurrences(of: #""foreground_pid":42"#, with: #""foreground_pid":99"#)
            let channel = ScriptedCmuxChannel()
            let session = CmuxHostLoopSession(exec: ScriptedCmuxExec([channel]))
            defer { Task { await channel.end() } }
            let delivered = try await AsyncDeadline.run(for: .seconds(10)) {
                let events = try await session.events()
                var pending = events.makeAsyncIterator()
                await channel.emit(#"{"t":"connected","gen":1,"socket":"fixture.sock"}"#)
                _ = try await pending.next()
                await channel.emit(previous)
                await channel.emit(json)
                try await waitForProjection("the host session to drain both inventories") { await channel.isDrained }
                await channel.end()
                let next = try await pending.next()
                let inventory = try #require(next, "Expected the coalesced inventory from the host session")
                let end = try await pending.next()
                #expect(end == nil)
                return inventory
            }
            f.link.eventsPipe.continuation.yield(delivered)
        case "connection":
            try f.emit(#"{"t":"connected","gen":2,"socket":"fixture.sock"}"#)
            try f.list(2, program: "claude", state: "working", title: "Updated")
        case "host idle":
            try f.list(1, program: "claude", state: "idle", title: "Updated")
        case "host done":
            try f.list(1, program: "claude", state: "done", title: "Updated")
        case "same process":
            try f.list(1, program: "claude", state: "working", title: "Updated")
        default:
            publish(nil)
        }
        let expected: AgentStatus = switch change {
        case "host idle", "host done", "same process": .blocked
        default: .working
        }
        if change != "hidden" {
            try await waitForProjection("the renamed workspace") { console.agents.first?.workspaceLabel == "Updated" }
        }
        try await waitForDisplay(expected, renamed: change != "hidden")
        #expect(console.chatDisplayAgents.first?.agent.status == expected)
        if change != "hidden" {
            publish(nil)
            let rawAgent = try #require(console.agents.first)
            try await waitForDisplay(rawAgent.agent.status)
            publish(run)
            try await waitForDisplay(expected)
            #expect(console.chatDisplayAgents.first?.agent.status == expected)
        }
        #expect(await f.link.commands.count == commands)
    }

    @Test(.timeLimit(.minutes(1))) func listAndSwitcherSortTheDisplayedAgesAndFollowActivity() async throws {
        let f = Fixture()
        let domain = "agents-sort-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let pins = PinnedAgentsStore(defaults: defaults)
        let store = ConsoleStore(prefetchesProcessBoundChats: false, pins: pins,
                                 connectCmux: { _, _ in f.link }, switcherDefaults: defaults)
        let list = ConsoleListPresentationStore(defaults: defaults)
        let kinds = ["claude", "agy", "claude", "claude", "claude", "claude", "omp", "claude", "omp", "omp", "agy"]
        let titles = ["Kevin", "Kernel", "Claude", "Backup", "Rewrite", "Fork", "IQ3", "Health", "MCM", "Recall", "Music"]
        let ages: [Int?] = [28, 22, 2, 2880, 120, 300, nil, 2880, nil, nil, 41]
        let panes = kinds.map { _ in UUID().uuidString }
        let now = 1_800_000_000_000
        pins.togglePin(hostID: f.host.id, paneID: panes[1])
        pins.togglePin(hostID: f.host.id, paneID: panes[0])
        func inventory(ompAge: Int? = nil, messageAge: Int? = nil) throws {
            let terminals: [[String: Any]] = panes.indices.map { i in
                var row: [String: Any] = ["id": panes[i], "title": titles[i], "agent_source": kinds[i],
                    "agent_state": i.isMultiple(of: 2) ? "idle" : "working", "foreground_pid": 50 + i]
                if let age = i == 8 ? messageAge : ages[i] {
                    row["summary"] = ["k": "said", "at": now - age * 60_000, "text": titles[i]]
                }
                if i == 8, let ompAge { row["output_at_ms"] = now - ompAge * 60_000 }
                return row
            }
            let wire: [String: Any] = ["t": "inventory", "gen": 1, "groups": [],
                "workspaces": [["id": f.workspace, "terminals": terminals]]]
            try f.emit(String(decoding: JSONSerialization.data(withJSONObject: wire), as: UTF8.self))
        }
        func flat() -> [String] { list.filteredAgentSlice(in: store).filtered.map(\.id.paneID) }
        func hostSection() -> [String] { list.sections(hosts: [f.host], console: store).flatMap(\.agents).map(\.id.paneID) }
        func chips() -> [String] {
            TerminalAgentSwitcherItem.items(for: store.switcherAgents, pins: pins) { _ in .heelerDefault }.map(\.id.paneID)
        }
        store.setHosts([f.host])
        defer { store.setHosts([]) }
        try f.emit(#"{"t":"connected","gen":1,"socket":"fixture.sock"}"#)
        try inventory()
        await store.reactivate()
        try await waitForProjection("all mixed-program rows") { chips().count == panes.count }
        let recent = [0, 1, 2, 10, 4, 5, 3, 7, 6, 8, 9].map { panes[$0] }
        #expect(flat() == recent)
        #expect(hostSection() == recent)
        #expect(chips() == recent)

        list.setScrollActive(true, userInitiated: true)
        list.updateScrollOffsetFromTop(156)
        let publications = store.chatDisplayPublicationCount
        try inventory(ompAge: 1)
        let updated = [0, 1, 8, 2, 10, 4, 5, 3, 7, 6, 9].map { panes[$0] }
        try await waitForProjection("OMP output reaches the strip") { chips() == updated }
        #expect(flat() == recent)
        list.setScrollActive(false)
        #expect(list.isOrderFrozen)
        #expect(flat() == recent)
        #expect(hostSection() == recent)
        list.setScrollActive(true, userInitiated: true)
        list.updateScrollOffsetFromTop(0)
        list.setScrollActive(false)
        #expect(!list.isOrderFrozen)
        #expect(flat() == updated)
        #expect(hostSection() == updated)
        let omp = try #require(store.switcherAgents.first { $0.id.paneID == panes[8] })
        let member = try #require(store.listMessageMember(for: omp))
        #expect(store.chatDisplayPublicationCount == publications)
        #expect(member.message == nil)
        #expect(member.activityAt == now - 60_000)

        try inventory(ompAge: 1, messageAge: 90)
        let withMessage = [0, 1, 2, 10, 8, 4, 5, 3, 7, 6, 9].map { panes[$0] }
        try await waitForProjection("a message-only refresh moves both surfaces") { chips() == withMessage }
        #expect(member.activityAt == now - 90 * 60_000)
        #expect(flat() == withMessage)
        #expect(hostSection() == withMessage)

        let name = try #require(AgentSwitcherOrder(rawValue: "name"))
        store.setSwitcherOrder(name)
        let named = [0, 1, 3, 2, 5, 7, 6, 8, 10, 9, 4].map { panes[$0] }
        try await waitForProjection("name order in the list and strip") { flat() == named && chips() == named }
        #expect(hostSection() == named)
        #expect(ConsoleStore(switcherDefaults: defaults).switcherOrder == name)
    }

    @Test(.timeLimit(.minutes(1))) func mixedAgentsAcrossWorkspacesSortStrictlyByRecencyTimestamp() async throws {
        let f = Fixture()
        let domain = "agents-recency-workspaces-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let pins = PinnedAgentsStore(defaults: defaults)
        let store = ConsoleStore(
            prefetchesProcessBoundChats: false, pins: pins,
            connectCmux: { _, _ in f.link }, switcherDefaults: defaults)
        let list = ConsoleListPresentationStore(defaults: defaults)
        #expect(store.switcherOrder == .recentActivity)
        #expect(list.mode == .flat)

        let wPersonal = UUID().uuidString
        let wApp = UUID().uuidString
        let wHeeler = UUID().uuidString
        let pAgyPersonal = UUID().uuidString
        let pClaudePersonal = UUID().uuidString
        let pAgyApp = UUID().uuidString
        let pCodexApp = UUID().uuidString
        let pOmpHeeler = UUID().uuidString
        let pAgyHeeler = UUID().uuidString
        let now = 1_800_000_000_000

        pins.togglePin(hostID: f.host.id, paneID: pAgyHeeler)

        func emitInventory(claudePersonalAgeMs: Int = 300_000) throws {
            let personalTerminals: [[String: Any]] = [
                [
                    "id": pAgyPersonal, "title": "Resume Review README Markdown",
                    "agent_source": "antigravity", "agent_state": "idle", "foreground_pid": 101,
                    "summary": ["k": "prompt", "at": now - 20_000, "text": "<USER_REQUEST> Review README </USER_REQUEST>"],
                ],
                [
                    "id": pClaudePersonal, "title": "health",
                    "agent_source": "claude_code", "agent_state": "idle", "foreground_pid": 102,
                    "summary": ["k": "said", "at": now - claudePersonalAgeMs, "text": "All 71 tests pass."],
                ],
            ]
            let appTerminals: [[String: Any]] = [
                [
                    "id": pAgyApp, "title": "Refactor Queue Worker Retry Loop",
                    "agent_source": "antigravity", "agent_state": "idle", "foreground_pid": 103,
                    "output_at_ms": now - 5_000,
                ],
                [
                    "id": pCodexApp, "title": "codex-fix",
                    "agent_source": "codex", "agent_state": "working", "foreground_pid": 104,
                    "summary": ["k": "said", "at": now - 120_000, "text": "Running migration."],
                ],
            ]
            let heelerTerminals: [[String: Any]] = [
                [
                    "id": pOmpHeeler, "title": "omp-worker",
                    "agent_source": "omp", "agent_state": "working", "foreground_pid": 105,
                ],
                [
                    "id": pAgyHeeler, "title": "PR Handoff And Open Tasks",
                    "agent_source": "antigravity", "agent_state": "idle", "foreground_pid": 106,
                    "summary": ["k": "said", "at": now - 600_000, "text": "Ready for review."],
                ],
            ]
            let wire: [String: Any] = [
                "t": "inventory",
                "gen": 1,
                "groups": [],
                "workspaces": [
                    ["id": wPersonal, "title": "Personal", "terminals": personalTerminals],
                    ["id": wApp, "title": "App", "terminals": appTerminals],
                    ["id": wHeeler, "title": "Heeler", "last_activity_at": Double(now - 60_000) / 1000.0, "terminals": heelerTerminals],
                ],
            ]
            try f.emit(String(decoding: JSONSerialization.data(withJSONObject: wire), as: UTF8.self))
        }

        store.setHosts([f.host])
        defer { store.setHosts([]) }
        try f.emit(#"{"t":"connected","gen":1,"socket":"fixture.sock"}"#)
        try emitInventory()
        await store.reactivate()
        try await waitForProjection("all mixed agents across 3 workspaces") {
            store.switcherAgents.count == 6
        }

        let expectedInitial = [pAgyHeeler, pAgyApp, pAgyPersonal, pOmpHeeler, pCodexApp, pClaudePersonal]
        #expect(list.filteredAgentSlice(in: store).filtered.map(\.id.paneID) == expectedInitial)
        #expect(store.switcherAgents.map(\.id.paneID) == expectedInitial)

        let agyAppAgent = try #require(store.switcherAgents.first { $0.id.paneID == pAgyApp })
        #expect(store.listMessageMember(for: agyAppAgent)?.activityAt == now - 5_000)
        let ompHeelerAgent = try #require(store.switcherAgents.first { $0.id.paneID == pOmpHeeler })
        #expect(store.listMessageMember(for: ompHeelerAgent)?.activityAt == now - 60_000)

        // Newest message in Personal immediately moves ahead of App without workspace grouping.
        try emitInventory(claudePersonalAgeMs: 1_000)
        let expectedUpdated = [pAgyHeeler, pClaudePersonal, pAgyApp, pAgyPersonal, pOmpHeeler, pCodexApp]
        try await waitForProjection("Personal claude moves ahead of App agy") {
            store.switcherAgents.map(\.id.paneID) == expectedUpdated
        }
        #expect(list.filteredAgentSlice(in: store).filtered.map(\.id.paneID) == expectedUpdated)
    }

    @Test func agyPromptBlockedMarksAttentionAndUnreadThenClearsWhenWorking() async throws {
        let f = Fixture()
        let store = ConsoleStore(prefetchesProcessBoundChats: false, connectCmux: { _, _ in f.link })
        let id = ConsoleAgent.ID(hostID: f.host.id, paneID: f.pane)
        let now = 1_796_308_000_000
        func emitState(_ agentState: String, summary: [String: Any]) throws {
            let wire: [String: Any] = [
                "t": "inventory",
                "gen": 1,
                "groups": [],
                "workspaces": [[
                    "id": f.workspace,
                    "title": "snapshot-tool",
                    "last_activity_at": Double(now) / 1000.0,
                    "terminals": [[
                        "id": f.pane,
                        "agent_source": "antigravity",
                        "agent_state": agentState,
                        "foreground_pid": 42,
                        "tty": "ttys013",
                        "current_directory": "/work/prune",
                        "title": "Antigravity",
                        "summary": summary,
                    ]],
                ]],
            ]
            try f.emit(String(decoding: JSONSerialization.data(withJSONObject: wire), as: UTF8.self))
        }

        store.setHosts([f.host])
        defer { store.setHosts([]) }
        try f.emit(#"{"t":"connected","gen":1,"socket":"fixture.sock"}"#)
        try emitState("Running", summary: ["k": "prompt", "text": "Fix bug", "at": now - 5_000])
        await store.reactivate()
        try await waitForProjection("initial working agy row") {
            store.agents.first { $0.id == id }?.agent.status == .working
        }
        #expect(!store.attentionAgentIDs.contains(id))
        #expect(!store.unread.isUnread(id))

        // Transition to blocked with ask summary -> Needs attention / Blocked badge, unread dot, and attention count
        try emitState("blocked", summary: ["k": "ask", "text": "Which database?", "at": now])
        try await waitForProjection("agy row becomes blocked with ask summary") {
            store.agents.first { $0.id == id }?.agent.status == .blocked && store.unread.isUnread(id)
        }
        #expect(store.attentionAgentIDs.contains(id))
        #expect(store.listMessageMember(for: try #require(store.agents.first { $0.id == id }))?.message?.text == "Which database?")

        // User answers / agy resumes working -> attention and blocked status clear
        try emitState("Running", summary: ["k": "said", "text": "Continuing.", "at": now + 2_000])
        try await waitForProjection("agy row clears blocked back to working") {
            store.agents.first { $0.id == id }?.agent.status == .working && !store.attentionAgentIDs.contains(id)
        }
        #expect(!store.unread.isUnread(id))
    }

    /// Mount the production surface under the same pane/opening identity as the detail column.
    private struct ChatMount: View {
        let store: ConsoleStore
        let selected: ConsoleAgent.ID
        let host: Host
        let settings: TerminalSettings
        let handoff = TerminalKeyboardHandoff()
        let inset = TerminalKeyboardInset()
        let appeared: () -> Void
        let disappeared: () -> Void

        var body: some View {
            if let row = store.detailAgent(for: selected) {
                AgentChatSurfaceView(
                    agent: row, program: .claude, console: store, terminal: settings, hosts: [host],
                    session: store.composerSession(for: row), keyboardHandoff: handoff, keyboardInset: inset,
                    isOnStage: { true }, onSwitch: { _ in }, onClosed: {}, canOpenTerminal: false,
                    isOpeningTerminal: false, openTerminal: {}, showChanges: nil, workspaceDrawer: nil,
                    selectSurface: { _ in })
                    .onAppear(perform: appeared)
                    .onDisappear(perform: disappeared)
                    .id(ConsoleDetailIdentity(shown: .agent(row.id), opening: 1))
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func burstInventoriesPublishTheLastOfThirteenRowsAtMostFourTimesASecond() async throws {
        let f = Fixture()
        let clock = ManualClock()
        let displayClock = BlockedCardClock(now: clock.clock.now, sleep: clock.parkedSleep)
        let store = ConsoleStore(prefetchesProcessBoundChats: false, connectCmux: { _, _ in f.link }, chatDisplayClock: displayClock)
        let panes = [f.pane] + (0..<12).map { _ in UUID().uuidString }
        func emit(_ frame: Int) throws {
            let states = ["working", "idle", "blocked"]
            let terminals = panes.enumerated().map { index, pane in
                #"{"id":"\#(pane)","agent_source":"claude","agent_state":"\#(states[(frame + index) % 3])","foreground_pid":\#(42 + index),"tty":"ttys013","current_directory":"/work","title":"tick \#(frame)"}"#
            }.joined(separator: ",")
            try f.emit(#"{"t":"inventory","gen":1,"workspaces":[{"id":"\#(f.workspace)","title":"work","terminals":[\#(terminals)]}],"groups":[]}"#)
        }
        store.setHosts([f.host])
        defer { store.setHosts([]) }
        try f.emit(#"{"t":"connected","gen":1,"socket":"fixture.sock"}"#)
        try emit(0)
        await store.reactivate()
        try await waitForProjection("all 13 agents", interval: .milliseconds(1)) { store.agents.count == 13 }
        let first = try #require(store.agents.first { $0.id.paneID == f.pane })
        let chat = try #require(store.chatStore(for: first, program: .claude))
        await f.link.files.setProcessEnvironment(["CMUX_SURFACE_ID": f.pane], forProcess: 42, name: "claude", start: "one")
        await f.answerAttaches()
        let run = try await store.readAgentScreen(f.pane, on: f.host.id).claudeRun
        let badge = try #require(chat.blocked.onVisibleClaudeDialogChange)
        let suite = "switcher-stress-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(themes: .init(defaults: defaults), zoom: .init(defaults: defaults),
                                        fonts: .init(defaults: defaults), snippets: .init(defaults: defaults))
        var appearances = 0
        var disappearances = 0
        let root = ChatMount(store: store, selected: first.id, host: f.host, settings: settings,
                             appeared: { appearances += 1 }, disappeared: { disappearances += 1 })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: root)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await waitForProjection("the Chat viewer to mount") { !chat.viewerTokens.isEmpty }
        let mountedViewers = chat.viewerTokens
        let firstPublication = store.chatDisplayPublicationCount
        let mounted = ConsoleDetailIdentity(shown: .agent(first.id), opening: 1)
        var publications: [ContinuousClock.Instant] = []
        var previous = store.chatDisplayAgents
        for frame in 1...200 {
            clock.advance(.milliseconds(50))
            try emit(frame)
            if frame.isMultiple(of: 20) { badge(frame.isMultiple(of: 40) ? nil : run) }
            try await waitForProjection("inventory frame \(frame)", interval: .milliseconds(1)) {
                store.agents.first?.agent.terminalTitle == "tick \(frame)"
            }
            if store.chatDisplayAgents != previous {
                publications.append(clock.clock.now())
                #expect(store.switcherAgents.map(\.id.paneID) == panes)
                previous = store.chatDisplayAgents
            }
            let current = try #require(store.detailAgent(for: first.id))
            #expect(store.chatStore(for: current, program: .claude) === chat)
            #expect(ConsoleDetailIdentity(shown: .agent(current.id), opening: 1) == mounted)
        }
        clock.advance(.milliseconds(250))
        try await waitForProjection("the trailing display publication", interval: .milliseconds(1)) {
            store.chatDisplayAgents.first?.agent.terminalTitle == "tick 200"
        }
        #expect(store.chatDisplayAgents.count == 13)
        #expect(!publications.isEmpty)
        #expect(publications.count <= 40)
        #expect(store.chatDisplayPublicationCount - firstPublication <= 41) // includes trailing deadline
        #expect(appearances == 1 && disappearances == 0)
        #expect(chat.viewerTokens == mountedViewers)
        #expect(chat.blocked.dialogWatchStarts == 1)
    }

    @Test(.timeLimit(.minutes(1))) func consoleChecksTheBoundSessionBeforeChatCanWrite() async throws {
        let f = Fixture()
        let console = ConsoleStore(prefetchesProcessBoundChats: false, connectCmux: { _, _ in f.link })
        console.setHosts([f.host])
        try f.inventory()
        await console.reactivate()
        defer { console.setHosts([]) }
        try await waitForProjection("the first listed agent", interval: .milliseconds(10)) { !console.agents.isEmpty }
        let agent = try #require(console.agents.first)
        let chat = try #require(console.chatStore(for: agent, program: .omp))
        let check = try #require(chat.composerSessionInputCheck)
        #expect(await !check())
    }
}

extension CmuxChatProjectionTests {
    /// Every key name Chat's cards, Stop, key bar and title rename produce.
    @Test(.timeLimit(.minutes(1))) func chatKeysReachTheTerminalAsTextOrAsACmuxKey() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.answerAttaches()
        let lease = try await p.openChat(f.pane)
        let text = ["1": "1", "2": "2", "9": "9", "a": "a", "f": "f", "k": "k", "n": "n", "G": "G",
                    "+": "+", "plus": "+", "space": " ", "ctrl+i": "\t", "ctrl+m": "\r",
                    "ctrl+_": "\u{1F}", "ctrl+/": "\u{1F}", "ctrl+^": "\u{1E}"]
        for (name, typed) in text {
            #expect(try await lease.write(.keys([name])) == .sent, "\(name)")
            #expect(await f.typed().last == .input(f.held, text: typed, paste: false), "\(name)")
        }
        let control = try ["c", "e", "q", "r", "u"].map { letter in
            ("ctrl+\(letter)", try #require(CmuxKey.control(Character(letter))))
        }
        let modified = try [("shift+left", "shift-left"), ("alt+e", "alt-e"), ("ctrl+]", "ctrl-]")].map { name, wire in
            (name, try #require(CmuxKey(named: wire)))
        }
        let named: [(String, CmuxKey)] = [
            ("esc", .escape), ("escape", .escape), ("enter", .enter), ("tab", .tab), ("shift+tab", .shiftTab),
            ("shift+enter", .shiftEnter), ("alt+enter", .altEnter), ("backspace", .backspace),
            ("up", .up), ("down", .down), ("left", .left), ("right", .right),
        ] + control + modified
        for (name, key) in named {
            #expect(try await lease.write(.keys([name])) == .sent, "\(name)")
            #expect(await f.typed().last == .key(f.held, key), "\(name)")
        }
        await lease.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12", "insert",
        "shift+home", "ctrl+home", "shift+end", "ctrl+end", "ctrl+page-up", "alt+page-down",
        "alt+.", "alt+-", "alt+1", "alt+9", "hyper+a", "\r", "\t", "\u{1B}", "", "nope",
    ])
    func aKeyCmuxCannotPressIsRefusedBeforeAnythingIsWritten(name: String) async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.answerAttaches()
        let lease = try await p.openChat(f.pane)
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) { try await lease.write(.keys(["1", name])) }
        #expect(await f.typed().isEmpty)
        await lease.close()
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedKeyLeavesTheNextOneFreeToGo() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        await #expect(throws: ChatKeysDropped.self) {
            try await p.sendAgentKeys(["f1"], to: f.pane)
        }
        try await p.sendAgentKeys(["1"], to: f.pane)
        #expect(await f.typed() == [.input(f.held, text: "1", paste: false)])
    }

    @Test(.timeLimit(.minutes(1))) func everyKeyThePlannersPressOnCapturedDialogsIsTyped() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.answerAttaches()
        let lease = try await p.openChat(f.pane)
        var pressed: Set<String> = []
        for stem in ["claude-02-c1-bash-blocked", "claude-08-c4-auq-q1", "claude-14-c4-review",
                     "claude-42-c8-phone-question-previews", "codex-01-x1-exec", "codex-05-x3-q2",
                     "omp-24-approval-a-dialog", "omp-27-ask-a-dialog", "opencode-10-permission-180",
                     "agy-30-perm-run-command-default-120x40", "grok-12-permission-command", "grok-15-question"] {
            let parsed = BlockedDialogParser.parse(try ScreenFixture.screen(stem), program: ScreenFixture.program(stem))
            let dialog = try #require(parsed.dialog, "\(stem)")
            let actions = [DialogAction.dismiss] + dialog.options.map { .choose(ordinal: $0.ordinal) }
            for action in actions {
                guard let plan = try? DialogActionPlanner.plan(action, for: dialog) else { continue }
                for case .keys(let keys) in plan.steps {
                    #expect(try await lease.write(.keys(keys)) == .sent, "\(stem) \(keys)")
                    pressed.formUnion(keys)
                }
            }
        }
        #expect(pressed.isSuperset(of: ["1", "esc", "enter"]))
        await lease.close()
    }

    @Test(.timeLimit(.minutes(1))) func onlyAWriteThatMayHaveLeftIsReportedAsUncertain() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.answerAttaches()
        let lease = try await p.openChat(f.pane)
        for code in [CmuxCommandError.Code.expired, .superseded, .stale, .notAttached] {
            await f.link.script { _ in throw CmuxFailure.command(.init(code: code, message: "refused")) }
            await #expect(throws: TerminalAttachInputError.sessionEnded) { try await lease.write(.keys(["1"])) }
        }
        for code in [CmuxCommandError.Code.notFound, .invalid, .revoked, .busy] {
            await f.link.script { _ in throw CmuxFailure.command(.init(code: code, message: "refused")) }
            await #expect(throws: HerdrCoreChatTyping.Refusal.self) { try await lease.write(.keys(["1"])) }
        }
        let unknown = CmuxFailure.command(.init(code: .unknownDelivery, message: "lost"))
        await f.link.script { _ in throw unknown }
        await #expect(throws: unknown) { try await lease.write(.keys(["1"])) }
        await f.link.script(nil)
        await lease.close()
    }

    @Test(.timeLimit(.minutes(1))) func everyReadOfASharedTerminalShowsTheScreenAsItIsNow() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches("before")
        let lease = try await p.openChat(f.pane)
        #expect(try await lease.read().screen.rows.first?.text.hasPrefix("before") == true)
        await f.answerAttaches("after")
        #expect(try await lease.read().screen.rows.first?.text.hasPrefix("after") == true)
        // A second attach would replace the attachment and drop the pane's size.
        #expect(await f.link.commands.filter { if case .attach = $0.1 { true } else { false } }.count == 1)
        await lease.close()
    }
}

extension CmuxChatProjectionTests {
    @Test(.timeLimit(.minutes(1))) func aScreenFromAnotherAttachmentIsNotShown() async throws {
        let f = Fixture()
        let p = try await f.connect(deadline: .milliseconds(200))
        defer { p.end() }
        await f.seed(start: "one")
        let lease = try await p.openChat(f.pane)
        try f.emit(#"{"t":"grid","gen":1,"surface_id":"\#(f.pane)","attachment":"an earlier one","grid":{"format":"cmux.render-grid.v1","columns":80,"rows":24,"row_spans":[]}}"#)
        await #expect(throws: AsyncDeadlineError.timedOut) { try await lease.read() }
        await lease.close()
    }
}

extension CmuxChatProjectionTests {
    @Test(.timeLimit(.minutes(1))) func aScreenReadBeforeTheSettleDoesNotAnswerACheck() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches("before")
        let lease = try await p.openChat(f.pane)
        _ = try await lease.read()
        await f.link.paint(nil)
        let asked = await f.link.commands.count
        let next = await f.link.nextScreen
        let check = Task { try await lease.read() }
        try await waitForProjection("the screen read’s transport command") { await f.link.commands.count > asked }
        func emit(_ text: String, sequence: Int) throws {
            f.link.eventsPipe.continuation.yield(
                try #require(Fixture.grid(of: f.pane, showing: text, sequence: sequence)))
        }
        try emit("still on its way", sequence: next - 1)
        try await Task.sleep(for: .milliseconds(100))
        try emit("current", sequence: next)
        #expect(try await check.value.screen.rows.first?.text.hasPrefix("current") == true)
        await lease.close()
    }
}

extension CmuxChatProjectionTests {
    /// Chat's key bar queues keys, so a Return could follow a key that never left.
    @Test(.timeLimit(.minutes(1))) func chatDropsEveryKeyQueuedBehindOneThatWasRefused() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        let pane = f.pane
        let keys = ChatAgentKeysStore { [weak p] names in try await p?.sendAgentKeys(names, to: pane) }
        let gate = ScriptedTransportCallGate()
        defer { Task { await gate.open() } }
        await f.link.script { command in
            guard case .input = command else { return }
            await gate.waitUntilOpen()
            throw CmuxFailure.command(.init(code: .expired, message: "late"))
        }
        let refused = Task { await keys.deliver(["x"]) }
        try await waitForProjection("entry into the held transport operation") { await gate.entryCount > 0 }
        let behind = Task { await keys.deliver(["enter"]) }
        try await Task.sleep(for: .milliseconds(100))
        await gate.open()
        #expect(await refused.value == .failed)
        #expect(await behind.value != .sent)
        #expect(await f.typed() == [.input(f.held, text: "x", paste: false)])
        #expect(keys.failure != nil)
        await f.link.script(nil)
        #expect(await keys.deliver(["1"]) == .sent)
        #expect(await f.typed().last == .input(f.held, text: "1", paste: false))
        #expect(keys.failure == nil)
    }
}

extension CmuxChatProjectionTests {
    /// Stop shows the reason a key was not sent, and the queue behind it goes too.
    @Test(.timeLimit(.minutes(1))) func aKeyCmuxCannotPressKeepsItsReasonForStop() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        let pane = f.pane
        let keys = ChatAgentKeysStore { [weak p] names in try await p?.sendAgentKeys(names, to: pane) }
        guard case .withheld(let reason) = await keys.deliver(["f1"]) else {
            Issue.record("A key that never left was reported as possibly sent")
            return
        }
        #expect(reason.contains("f1"))
        #expect(keys.failure == reason)
        #expect(await f.typed().isEmpty)
    }
}

extension CmuxChatProjectionTests {
    /// A Terminal view and Chat can be on one pane at once.
    @Test(.timeLimit(.minutes(1))) func chatPressesNoEnterAfterATerminalViewTypedBehindItsPaste() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        let (terminal, run) = try await f.openTerminal(on: p)
        defer { run.cancel() }
        let gate = ScriptedTransportCallGate()
        defer { Task { await gate.open() } }
        await f.link.script { command in
            guard case .input(_, _, true) = command else { return }
            await gate.waitUntilOpen()
        }
        let offered = p.checkedComposerSend(for: f.pane, keepingTo: TerminalCorePin(joined: p.inventoryCore),
                                            live: { p })
        let send = try #require(offered)
        let outcome = Task { await send.send("draft", route: .terminal, attach: nil, verifying: nil) }
        try await waitForProjection("entry into the held transport operation") { await gate.entryCount > 0 }
        // It waits its turn behind the paste, and counts from the moment it is typed.
        let screen = try await p.openSurface(f.pane, user: UUID())
        terminal.send(Data(" && more".utf8))
        try await waitForProjection("Terminal input to enter the queue") { screen.localWrites > 0 }
        await gate.open()
        guard case .refused(.notSubmitted) = await outcome.value else {
            Issue.record("A draft joined by other typing was not held")
            return
        }
        try await waitForProjection("both queued inputs") { await f.typed().count >= 2 }
        #expect(await f.typed() == [
            .input(f.held, text: "draft", paste: true), .input(f.held, text: " && more", paste: false),
        ])
        await terminal.end()
        try await run.value
    }
}

extension CmuxChatProjectionTests {
    /// Once Chat has checked and is pressing Enter, nothing may get in front of
    /// it: the key goes to the Host only after Enter is answered.
    @Test(.timeLimit(.minutes(1))) func aTerminalKeyTypedBehindAChatEnterStaysBehindIt() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        let (terminal, run) = try await f.openTerminal(on: p)
        defer { run.cancel() }
        let gate = ScriptedTransportCallGate()
        defer { Task { await gate.open() } }
        await f.link.script { command in
            guard case .key = command else { return }
            await gate.waitUntilOpen()
        }
        let offered = p.checkedComposerSend(for: f.pane, keepingTo: TerminalCorePin(joined: p.inventoryCore),
                                            live: { p })
        let send = try #require(offered)
        let outcome = Task { await send.send("draft", route: .terminal, attach: nil, verifying: nil) }
        try await waitForProjection("entry into the held transport operation") { await gate.entryCount > 0 }
        terminal.send(Data("late".utf8))
        try await Task.sleep(for: .milliseconds(300))
        #expect(await f.typed() == [.input(f.held, text: "draft", paste: true), .key(f.held, .enter)])
        await gate.open()
        #expect(await outcome.value == .submitted)
        try await waitForProjection("the paste, Enter and Terminal key") { await f.typed().count >= 3 }
        #expect(await f.typed().last == .input(f.held, text: "late", paste: false))
        await terminal.end()
        try await run.value
    }
}

extension CmuxChatProjectionTests {
    /// A Terminal answer still on its way can close the dialog Chat is looking
    /// at and open the next one.
    @Test(.timeLimit(.minutes(1))) func chatAnswersNothingReadWhileATerminalWriteWasStillOnItsWay() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        let (terminal, run) = try await f.openTerminal(on: p)
        defer { run.cancel() }
        let gate = ScriptedTransportCallGate()
        defer { Task { await gate.open() } }
        await f.link.script { command in
            guard case .input = command else { return }
            await gate.waitUntilOpen()
        }
        terminal.send(Data("1".utf8))
        try await waitForProjection("entry into the held transport operation") { await gate.entryCount > 0 }
        let chat = try #require(p.checkedChatTyping(at: f.pane) as? CmuxChatTyping)
        _ = try await chat.readScreen()
        let answer = Task { try await chat.blockedScreen.type(.keys(["2"]), whileShowing: { _ in true }) }
        try await Task.sleep(for: .milliseconds(300))
        await gate.open()
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) { try await answer.value }
        #expect(await f.typed() == [.input(f.held, text: "1", paste: false)])
        await terminal.end()
        try await run.value
    }
}

extension CmuxChatProjectionTests {
    enum Held: CaseIterable {
        case key, paste, scroll
    }

    /// A view's input waits behind whatever it is sending, such as a take of
    /// the size, and would reach the program after Chat's answer.
    @Test(.timeLimit(.minutes(1)), arguments: Held.allCases)
    func chatAnswersNothingWhileATerminalViewStillHoldsInput(held: Held) async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        let (terminal, run) = try await f.openTerminal(on: p)
        defer { run.cancel() }
        let ownership = try #require(terminal.sizeOwnership)
        let gate = ScriptedTransportCallGate()
        defer { Task { await gate.open() } }
        await f.link.script { command in
            guard case .viewport = command else { return }
            await gate.waitUntilOpen()
        }
        let take = Task { await ownership.take() }
        try await waitForProjection("entry into the held transport operation") { await gate.entryCount > 0 }
        switch held {
        case .key: terminal.send(Data("1".utf8))
        case .paste: try #require(terminal.paster).paste("1")
        case .scroll: terminal.scroll(Data("\u{1B}[<64;8;5M".utf8), rows: 3)
        }
        let chat = try #require(p.checkedChatTyping(at: f.pane) as? CmuxChatTyping)
        _ = try await chat.readScreen()
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) {
            try await chat.blockedScreen.type(.keys(["2"]), whileShowing: { _ in true })
        }
        #expect(await f.typed().isEmpty)
        await gate.open()
        #expect(await take.value == .taken)
        if held != .scroll {
            try await waitForProjection("the Terminal’s queued input") { await f.typed().count > 0 }
            #expect(await f.typed() == [.input(f.held, text: "1", paste: held == .paste)])
        }
        await terminal.end()
        try await run.value
    }
}

extension CmuxChatProjectionTests {
    /// An older cmux answers with the Mac's view, which may be scrolled back
    /// over a prompt the program has long left.
    @Test(.timeLimit(.minutes(1))) func aChatSendOverAViewportScreenPastesNothing() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.link.paint { [pane = f.pane] sequence in
            Fixture.grid(of: pane, showing: "ready", sequence: sequence, anchor: "viewport")
        }
        let offered = p.checkedComposerSend(for: f.pane, keepingTo: TerminalCorePin(joined: p.inventoryCore),
                                            live: { p })
        let send = try #require(offered)
        guard case .refused(.inputNotReady) = await send.send("draft", route: .terminal, attach: nil, verifying: nil)
        else {
            Issue.record("A send rested on a screen that may be scrolled back")
            return
        }
        #expect(await f.typed().isEmpty)
    }
}

extension CmuxChatProjectionTests {
    @Test(.timeLimit(.minutes(1))) func aCheckedWriteIsRefusedOnceTheNewestScreenMayBeScrolledBack() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        let lease = try await p.openChat(f.pane)
        let read = try await lease.read()
        #expect(read.showsLiveRows)
        let surface = try await p.openSurface(f.pane, user: UUID())
        let sequence = await f.link.nextScreen
        f.link.eventsPipe.continuation.yield(try #require(
            Fixture.grid(of: f.pane, showing: "scrolled back", sequence: sequence, anchor: "viewport")))
        try await waitForProjection("the replacement viewport") { surface.grid?.showsLiveRows == false }
        await #expect(throws: HerdrCoreChatTyping.Refusal.self) {
            try await lease.writeUnlessTyped(.keys(["1"]), read.localWrites, { _ in })
        }
        #expect(await f.typed().isEmpty)
        // A key the user presses rests on no screen.
        #expect(try await lease.write(.keys(["esc"])) == .sent)
        #expect(await f.typed().count == 1)
        await lease.close()
    }
}

extension CmuxChatProjectionTests {
    enum Moved: CaseIterable {
        case nothing, screen, foreground, pasteMode
    }

    /// Checking an answer reads the transcript, and the pane can move on
    /// meanwhile. The same screen sent again is still what was checked.
    @Test(.timeLimit(.minutes(1)), arguments: Moved.allCases)
    func aCardAnswerGoesOnlyOverWhatItWasCheckedOn(moved: Moved) async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches("first question")
        let chat = try #require(p.checkedChatTyping(at: f.pane) as? CmuxChatTyping)
        _ = try await chat.readScreen()
        let gate = ScriptedTransportCallGate()
        defer { Task { await gate.open() } }
        let answer = Task {
            try await chat.blockedScreen.type(.paste("one\ntwo"), whileShowing: { _ in
                await gate.waitUntilOpen()
                return true
            })
        }
        try await waitForProjection("entry into the held transport operation") { await gate.entryCount > 0 }
        let surface = try await p.openSurface(f.pane, user: UUID())
        if moved == .foreground {
            try f.list(1, foreground: 99)
            try await waitForProjection("the new foreground process") {
                p.inventory?.workspaces.first?.terminals.first?.foregroundPID == 99
            }
        }
        let sequence = await f.link.nextScreen
        f.link.eventsPipe.continuation.yield(try #require(Fixture.grid(
            of: f.pane, showing: moved == .screen ? "second question" : "first question", sequence: sequence,
            bracketedPaste: moved != .pasteMode)))
        try await waitForProjection("the replacement grid sequence") { surface.gridSequence >= sequence }
        await gate.open()
        if moved == .nothing {
            try await answer.value
            #expect(await f.typed().count == 1)
        } else {
            await #expect(throws: HerdrCoreChatTyping.Refusal.self) { try await answer.value }
            #expect(await f.typed().isEmpty)
        }
    }
}

extension CmuxChatProjectionTests {
    @Test(.timeLimit(.minutes(1)), arguments: ["live", "viewport", "answered", "reconnect", "coveredBeforeReconnect"])
    func notificationTapReadsOnlyItsPaneAndNeverSendsInput(_ scenario: String) async throws {
        let f = Fixture()
        let console = ConsoleStore(prefetchesProcessBoundChats: false, connectCmux: { _, _ in f.link })
        console.setHosts([f.host])
        defer { console.setHosts([]) }
        try f.inventory()
        await console.reactivate()
        try await waitForProjection("the first listed agent") { !console.agents.isEmpty }
        let row = try #require(console.agents.first)
        let router = AgentNotificationRouter()
        router.agentsDidChange([row])
        router.path = [row.id]
        router.open(AgentNotificationTarget(hostID: row.hostID, paneID: f.pane, checksForCard: true))
        let pin = TerminalCorePin()
        let ticket = try #require(router.cardLanding)
        if scenario == "reconnect" || scenario == "coveredBeforeReconnect" {
            try f.emit(#"{"t":"connected","gen":1,"socket":"fixture.sock"}"#)
            try await waitForProjection("the notification host to reconnect") { console.hostStatuses[row.hostID] == .connecting }
            #expect(console.detailAgent(for: row.id) != nil)
            #expect(!console.notificationCardReady(for: row, keepingTo: pin))
            #expect(router.cardLanding == ticket)
            #expect(await f.link.commands.isEmpty)
            if scenario == "coveredBeforeReconnect" {
                router.userNavigated(in: row.id)
                #expect(!router.takeShellReturn(for: row.id, repeatLanding: router.repeatLandings))
            }
            try f.list(1)
            try await waitForProjection("fresh notification inventory") { console.hostStatuses[row.hostID] == .connected }
        }
        await f.seed(start: "one")

        let capture = try ScreenFixture.screen("omp-24-approval-a-dialog").rows.map(\.text)
        let first = try #require(capture.firstIndex { $0.hasPrefix("╭─ Allow tool: bash") })
        let last = try #require(capture[first...].firstIndex { $0.hasPrefix("╰─") })
        let rows = scenario == "answered" ? ["Ready"] : Array(capture[first...last])
        let spans: [[String: Any]] = rows.enumerated().map { ["row": $0.offset, "column": 0, "text": $0.element] }
        let line = try JSONSerialization.data(withJSONObject: ["grid": [
            "format": "cmux.render-grid.v1", "columns": 120, "rows": rows.count, "row_spans": spans,
            "anchor": scenario == "viewport" ? "viewport" : "screen",
        ] as [String: Any]])
        await f.link.paint { [attachment = f.held] sequence in
            .grid(CmuxGridFrame(generation: 1, attachment: attachment, sequence: sequence, line: line))
        }

        #expect(console.notificationCardReady(for: row, keepingTo: pin))
        let found = await router.checkCard(ticket, for: row.id) {
            await console.hasNotificationCard(for: row, program: .omp, keepingTo: pin)
        }
        #expect(found == (scenario == "live" || scenario == "reconnect"))
        let commands = await f.link.commands.map(\.1)
        let attached = commands.compactMap { command -> String? in
            if case .attach(let pane, _) = command { return pane }
            return nil
        }
        #expect(attached == (scenario == "coveredBeforeReconnect" ? [] : [f.pane]))
        #expect(await f.typed().isEmpty)
    }
}

extension CmuxChatProjectionTests {
    /// A Composer lives across a reconnect, so what it sends through is read
    /// when it sends.
    @Test(.timeLimit(.minutes(1))) func aComposerSendMadeBeforeAReconnectTypesOnTheNewConnection() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        let offered = p.checkedComposerSend(for: f.pane, keepingTo: TerminalCorePin(joined: p.inventoryCore), live: { p })
        let send = try #require(offered as? CmuxComposerSend)
        let before = send.typing
        try f.inventory(2)
        try await waitForProjection("inventory from the second connection") { p.generation == 2 && !p.isAwaitingSnapshot }
        let now = try #require(p.checkedChatTyping(at: f.pane) as? CmuxChatTyping)
        #expect(before !== now)
        #expect(send.typing === now)
    }
}

extension CmuxChatProjectionTests {
    enum Occupant { case same, another }

    /// A Composer kept across a reconnect sends to what it was opened on, and
    /// to nothing else.
    @Test(.timeLimit(.minutes(1)), arguments: [Occupant.same, .another])
    func aRetainedComposerSendsOnlyToTheAgentItWasOpenedOn(occupant: Occupant) async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        await f.seed(start: "one")
        await f.answerAttaches()
        let offered = p.checkedComposerSend(for: f.pane, keepingTo: TerminalCorePin(joined: p.inventoryCore), live: { p })
        let send = try #require(offered)
        // Whatever now runs in the pane could take the draft. One process
        // entry answers for pid 42, so the first agent's is replaced.
        if occupant == .another {
            await f.link.files.setProcessEnvironment(["CMUX_SURFACE_ID": f.pane], forProcess: 42, name: "codex", start: "one")
        }
        // The loop numbers every screen it sends with the connection it is on.
        await f.answerAttaches(generation: 2)
        try f.emit(#"{"t":"connected","gen":2,"socket":"fixture.sock"}"#)
        try f.list(2, program: occupant == .same ? "omp" : "codex")
        try await waitForProjection("inventory from the second connection") { p.generation == 2 && !p.isAwaitingSnapshot }
        let outcome = await send.send("draft", route: .terminal, attach: nil, verifying: nil)
        let typed = await f.typed()
        switch occupant {
        case .same:
            #expect(outcome == .submitted)
            #expect(typed == [.input(f.held, text: "draft", paste: true), .key(f.held, .enter)])
        case .another:
            guard case .failed = outcome else {
                Issue.record("Sent to another agent: \(outcome)")
                return
            }
            #expect(typed.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func verifiedChatHolderCachesAcrossReadsAndInvalidatesOnStartChange() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }
        let start1 = "Wed Apr  8 12:00:00 2026"
        let start2 = "Wed Apr  8 12:05:00 2026"
        try f.emit(#"{"t":"inventory","gen":1,"workspaces":[{"id":"\#(f.workspace)","title":"Build","terminals":[{"id":"\#(f.pane)","agent_source":"claude","agent_state":"blocked","tty":"ttys013","foreground_pid":42,"foreground_start":"\#(start1)","current_directory":"/work"}]}],"groups":[]}"#)
        try await waitForProjection("inventory with foreground_start") {
            p.agentsByPane[f.pane]?.agent.kind == "claude"
                && p.inventory?.workspaces.first?.terminals.first?.foregroundStart == start1
        }
        await f.link.files.setProcessEnvironment(["CMUX_SURFACE_ID": f.pane], forProcess: 42, name: "claude", start: start1)
        await f.answerAttaches()
        let lease = try await p.openChat(f.pane)

        let first = try await lease.read()
        let second = try await lease.read()
        let third = try await lease.read()
        #expect(first.screen.cmuxDialogRead?.holder.start == start1)
        #expect(second.screen.cmuxDialogRead?.holder == first.screen.cmuxDialogRead?.holder)
        #expect(third.screen.cmuxDialogRead?.holder == first.screen.cmuxDialogRead?.holder)
        #expect(await f.link.files.processReadRequests.count == 1)

        // PID reuse with a new process start time must invalidate the cache and re-verify.
        await f.link.files.setProcessEnvironment(["CMUX_SURFACE_ID": f.pane], forProcess: 42, name: "claude", start: start2)
        try f.emit(#"{"t":"inventory","gen":1,"workspaces":[{"id":"\#(f.workspace)","title":"Build","terminals":[{"id":"\#(f.pane)","agent_source":"claude","agent_state":"blocked","tty":"ttys013","foreground_pid":42,"foreground_start":"\#(start2)","current_directory":"/work"}]}],"groups":[]}"#)
        try await waitForProjection("updated foreground_start") {
            p.inventory?.workspaces.first?.terminals.first?.foregroundStart == start2
        }
        let fourth = try await lease.read()
        #expect(fourth.screen.cmuxDialogRead?.holder.start == start2)
        #expect(await f.link.files.processReadRequests.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func checkChatSessionThrowsTransportErrorWhenDisconnectedInsteadOfCannotTell() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }

        await p.suspend()
        do {
            let evidence = try await p.checkChatSession(paneID: f.pane, program: .omp)
            Issue.record("Expected TransportError.sshUnreachable while disconnected, got \(evidence)")
        } catch let error as TransportError {
            if case .sshUnreachable = error {} else {
                Issue.record("Expected TransportError.sshUnreachable, got \(error)")
            }
        }
    }

    @Test func chatScreenForwardsLiveCursorAndDropsOutOfBoundsCursor() throws {
        let json = ##"{"format":"cmux.render-grid.v1","columns":62,"rows":5,"cursor":{"row":1,"column":2,"visible":true,"style":"block","blinking":true},"styles":[{"id":1,"foreground":"#3C4043","foreground_source":"rgb"},{"id":2,"foreground":"#8AB4F8","foreground_source":"rgb"}],"row_spans":[{"row":0,"column":0,"text":"╭────────────────────────────────────────────────────────────╮","style_id":1},{"row":1,"column":0,"text":">","style_id":2},{"row":1,"column":1,"text":" "},{"row":2,"column":0,"text":"╰────────────────────────────────────────────────────────────╯","style_id":1},{"row":3,"column":0,"text":"? for shortcuts","style_id":1}]}"##
        let grid = try JSONDecoder().decode(CmuxGrid.self, from: Data(json.utf8))
        let screen = grid.chatScreen

        #expect(screen.cursor == ScreenCursor(row: 1, column: 2, visible: true))
        #expect(InputBoxStateDetector.detect(screen, program: .agy) == .empty(placeholder: nil))

        var outOfBounds = grid
        outOfBounds.cursor = CmuxGrid.Cursor(row: 99, column: 2, visible: true)
        #expect(outOfBounds.chatScreen.cursor == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func checkChatSessionReturnsLaunchingUntilCmuxResolvesForegroundPIDThenNoConversationYetForFreshAgy() async throws {
        let f = Fixture()
        let p = try await f.connect()
        defer { p.end() }

        // Brand-new cmux surface reported with agent_source before foreground_pid/tty arrive.
        try f.emit(#"{"t":"inventory","gen":1,"workspaces":[{"id":"\#(f.workspace)","title":"Swarm","terminals":[{"id":"\#(f.pane)","agent_source":"agy","agent_state":"idle","current_directory":"/var/empty"}]}],"groups":[]}"#)
        try await waitForProjection("agy terminal without foreground_pid") {
            p.agentsByPane[f.pane]?.agent.kind == "agy"
                && p.inventory?.workspaces.first?.terminals.first?.foregroundPID == nil
        }

        let beforeRevision = p.sessionEventRevision(of: f.pane)
        #expect(try await p.checkChatSession(paneID: f.pane, program: .agy) == .launching)

        // Once cmux resolves foreground_pid + tty, the revision advances and a fresh shimmed agy
        // (`--project=swarm`) resolves to noConversationYet instead of cannotTellSession.
        await f.link.files.setProcessEnvironment(
            ["CMUX_SURFACE_ID": f.pane, "HOME": "/var/empty"],
            forProcess: 42,
            name: "agy",
            start: "Mon Dec 28 21:28:18 2026",
            argv: ["/opt/bin/agy", "--project=swarm"],
            openFiles: []
        )
        try f.list(1, foreground: 42, program: "agy", state: "idle", title: "Swarm")
        try await waitForProjection("resolved foreground_pid for agy") {
            p.inventory?.workspaces.first?.terminals.first?.foregroundPID == 42
                && p.sessionEventRevision(of: f.pane) != beforeRevision
        }

        #expect(try await p.checkChatSession(paneID: f.pane, program: .agy) == .unavailable(.noConversationYet(.agy)))
    }
}
